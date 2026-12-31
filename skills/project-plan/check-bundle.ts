#!/usr/bin/env bun
/**
 * check-bundle.ts <tickets.yaml> [conventions.yaml]
 *
 * Reads a /project-plan bundle against the repo's conventions and prints:
 *   HOLD       a declared file matches merge.human_paths, so a person must
 *              merge that ticket's PR. Exit 0: a hold is a fact to plan around.
 *   COMPANION  a declared file matches a companions `when`, but an `also` path
 *              is not declared. Exit 1: add it to the ticket's files.
 *   GONE       a declared file was on the default branch when the bundle was
 *              last edited and is not there now. Exit 0: re-read the ticket
 *              against the branch before starting it. A finished ticket may
 *              have removed the file itself, so ignore those.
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
let gone = 0

// The commit that last edited this bundle on the default branch. Empty while
// the bundle is still being written, when there is nothing to compare with.
const planned = (await $`git log -1 --format=%H origin/HEAD -- ${bundle}`.nothrow().quiet().text()).trim()
const onBranch = async (rev: string, file: string) =>
  (await $`git cat-file -e ${`${rev}:${file}`}`.nothrow().quiet()).exitCode === 0

for (const ticket of tickets) {
  const files = ticket.files ?? []
  const name = ticket.id ?? ticket.title
  for (const file of files) {
    const pattern = humanPaths.find((p) => matches(p, file))
    if (pattern) {
      holds++
      console.log(`HOLD ${name}: ${file} matches ${pattern}`)
    }
    if (planned && (await onBranch(planned, file)) && !(await onBranch("origin/HEAD", file))) {
      gone++
      console.log(`GONE ${name}: ${file} was removed since the bundle was last edited`)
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
  `checked ${tickets.length} tickets against ${humanPaths.length} human_paths and ${companions.length} companion rules: ${holds} holds, ${missing} missing companions, ${planned ? `${gone} gone since ${planned.slice(0, 7)}` : "gone files not checked (bundle not on the default branch)"}`,
)
process.exit(missing ? 1 : 0)
