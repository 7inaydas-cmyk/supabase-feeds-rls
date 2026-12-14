/**
 * Load a JSON or CSV partner feed into staging, then ask Postgres to process it.
 *
 *   npx tsx scripts/import-feed.ts <file> --partner <slug> --feed <name> [--force]
 *   npx tsx scripts/import-feed.ts --stale
 *
 * Needs the API URL and the secret key in the environment (see README).
 * The secret key bypasses RLS, so it belongs on a server only. This script never writes it to disk.
 */
import { readFileSync } from 'node:fs'
import { extname } from 'node:path'
import { createClient } from '@supabase/supabase-js'

type Row = Record<string, unknown>

function env(...names: string[]): string {
  for (const n of names) if (process.env[n]) return process.env[n] as string
  console.error(`Missing environment variable, set one of: ${names.join(', ')}`)
  console.error('Tip: set -a; eval "$(npx supabase status -o env)"; set +a')
  process.exit(2)
}

export function parseCsv(text: string): Row[] {
  // Feeds that write prices as 12,99 usually separate columns with a semicolon.
  const header1 = text.split(/\r?\n/, 1)[0] ?? ''
  const sep = header1.split(';').length > header1.split(',').length ? ';' : ','
  const rows: string[][] = []
  let row: string[] = []
  let cell = ''
  let quoted = false
  for (let i = 0; i < text.length; i++) {
    const c = text[i]
    if (quoted) {
      if (c === '"' && text[i + 1] === '"') { cell += '"'; i++ }
      else if (c === '"') quoted = false
      else cell += c
    } else if (c === '"') quoted = true
    else if (c === sep) { row.push(cell); cell = '' }
    else if (c === '\n' || c === '\r') {
      if (c === '\r' && text[i + 1] === '\n') i++
      row.push(cell); cell = ''
      if (row.some((v) => v !== '')) rows.push(row)
      row = []
    } else cell += c
  }
  row.push(cell)
  if (row.some((v) => v !== '')) rows.push(row)
  const [header, ...body] = rows
  if (!header) return []
  return body.map((r) => Object.fromEntries(header.map((h, i) => [h.trim(), r[i] === '' ? null : r[i]])))
}

function parseFile(path: string): Row[] {
  const text = readFileSync(path, 'utf8')
  if (extname(path).toLowerCase() === '.csv') return parseCsv(text)
  const data = JSON.parse(text)
  if (Array.isArray(data)) return data
  if (Array.isArray(data.items)) return data.items
  throw new Error('JSON feed must be an array or an object with an "items" array')
}

function arg(name: string): string | undefined {
  const i = process.argv.indexOf(`--${name}`)
  return i > -1 ? process.argv[i + 1] : undefined
}

async function main() {
  const url = env('SUPABASE_URL', 'API_URL')
  // The sb_secret_ key first. The legacy service_role names are a fallback for older projects.
  const key = env('SUPABASE_SECRET_KEY', 'SECRET_KEY', 'SUPABASE_SERVICE_ROLE_KEY', 'SERVICE_ROLE_KEY')
  const sb = createClient(url, key, { auth: { persistSession: false } })

  if (process.argv.includes('--stale')) {
    const { data, error } = await sb.rpc('stale_feeds')
    if (error) throw error
    console.log(data.length ? data : 'No stale feeds.')
    return
  }

  const file = process.argv[2]
  const partner = arg('partner')
  if (!file || file.startsWith('--') || !partner) {
    console.error('Usage: import-feed.ts <file.json|file.csv> --partner <slug> --feed <name> [--force]')
    process.exit(2)
  }

  const rows = parseFile(file)
  console.log(`Read ${rows.length} rows from ${file}`)

  const started = await sb.rpc('start_feed_run', { p_partner_slug: partner, p_feed_name: arg('feed') ?? 'main' })
  if (started.error) throw started.error
  const runId = started.data as string

  for (let i = 0; i < rows.length; i += 500) {
    const chunk = rows.slice(i, i + 500).map((payload, j) => ({ run_id: runId, row_no: i + j + 1, payload }))
    const { error } = await sb.from('feed_rows_staging').insert(chunk)
    if (error) throw error
  }

  const processed = await sb.rpc('process_feed_run', { p_run_id: runId, p_force: process.argv.includes('--force') })
  if (processed.error) throw processed.error
  const r = processed.data
  console.log(`Run ${runId}: ${r.status}`)
  console.log(
    `  total ${r.rows_total}, valid ${r.rows_valid}, quarantined ${r.rows_quarantined}, duplicates ${r.rows_duplicate}`,
  )
  if (r.status === 'succeeded') {
    console.log(
      `  inserted ${r.rows_inserted}, updated ${r.rows_updated}, unchanged ${r.rows_unchanged}, withdrawn ${r.products_withdrawn}`,
    )
  } else if (r.note) console.log(`  ${r.note}`)

  const q = await sb.from('feed_quarantine').select('row_no, reason').eq('run_id', runId).order('row_no')
  for (const row of q.data ?? []) console.log(`  quarantined row ${row.row_no}: ${row.reason}`)
}

main().catch((e) => { console.error(e instanceof Error ? e.message : e); process.exit(1) })
