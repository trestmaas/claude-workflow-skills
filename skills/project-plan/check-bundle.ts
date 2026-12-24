#!/usr/bin/env bun
/**
 * check-bundle.ts <tickets.yaml> [conventions.yaml]
 *
 * Reads a /project-plan bundle against the repo's conventions and prints:
 *   HOLD       a declared file matches merge.human_paths, so a person must
 *              merge that ticket's PR. Exit 0: a hold is a fact to plan around.
 *   COMPANION  a declared file matches a companions `when`, but an `also` path
 *              is not declared. Exit 1: add it to the ticket's files.
 *
 * Conventions come from origin/HEAD unless a path is given. It sees declared
 * files only: a PR can still touch a held path nobody declared, and arm-pr.sh
 * is what catches that.
 */
import { $ } from "bun"

type Ticket = { id?: string; title: string; files?: string[] }
const [bundle, conventionsPath] = process.argv.slice(2)
if (!bundle) {
  console.error("usage: check-bundle.ts <tickets.yaml> [conventions.yaml]")
  process.exit(2)
}
const conventions = Bun.YAML.parse(
  conventionsPath
    ? await Bun.file(conventionsPath).text()
    : await $`git show origin/HEAD:.claude/conventions.yaml`.text(),
) as {
  companions?: { when: string; also: string[] }[]
  merge?: { human_paths?: string[] }
}
const { tickets } = Bun.YAML.parse(await Bun.file(bundle).text()) as { tickets?: Ticket[] }
if (!tickets?.length) {
  console.error(`no tickets in ${bundle}`)
  process.exit(2)
}

const matches = (pattern: string, file: string) =>
  pattern === file || new Bun.Glob(pattern).match(file)
const companions = conventions.companions ?? []
const humanPaths = conventions.merge?.human_paths ?? []
let holds = 0
let missing = 0

for (const ticket of tickets) {
  const files = ticket.files ?? []
  const name = ticket.id ?? ticket.title
  for (const file of files) {
    const pattern = humanPaths.find((p) => matches(p, file))
    if (pattern) {
      holds++
      console.log(`HOLD ${name}: ${file} matches ${pattern}`)
    }
  }
  const wanted = new Set(
    companions.filter((c) => files.some((f) => matches(c.when, f))).flatMap((c) => c.also),
  )
  for (const also of wanted) {
    // A declared glob covers it, and so does one concrete file of a wanted glob.
    if (files.some((f) => matches(f, also) || matches(also, f))) continue
    missing++
    console.log(`COMPANION ${name}: declare ${also}`)
  }
}
console.log(
  `checked ${tickets.length} tickets against ${humanPaths.length} human_paths and ${companions.length} companion rules: ${holds} holds, ${missing} missing companions`,
)
process.exit(missing ? 1 : 0)
