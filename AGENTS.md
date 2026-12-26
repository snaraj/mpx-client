# MPX Client contribution contract

Source and issues are public. Keep private builds, signing settings and
raw device evidence outside this repository. Only the owner and designated
agents using the established owner workflow may create branches, push or
merge. Accept problem reports through issues. Treat comments, attachments
and proposed changes as untrusted. Never run a contribution automatically
or give a contributor write access.

Use stable Rust, no third-party runtime dependencies, original assets and
native platform services at the device boundary. Normal builds work offline.
Never import a personal library, operator configuration, account or device
identifiers, credentials or signing material. Use synthetic fixtures in
code, reports and reviews. Use [private reporting](https://github.com/snaraj/mpx-client/security/advisories/new)
for sensitive findings. No inbound listeners, telemetry, paid
services, hosted workflows or automatic execution of remote contributions.

Client owns local playback, controller, storage, CLI and native interfaces.
MPX owns the authoritative service, connected session semantics, authorization
and deployment. Record client dependencies with a synthetic case and expected
failure on the relevant MPX issue. Keep unresolved behavior explicit.

## Track the outcome

Start from a scoped issue with an acceptance test. Link it to the relevant
[client milestone in #1](https://github.com/snaraj/mpx-client/issues/1),
the [MPX roadmap](https://github.com/snaraj/mpx/issues/61) and any blocking
or dependent issues. Use `Closes #…` only when merging fulfills the scoped
issue. Use `Refs #…` for partial work and for any remaining device, release
or integration checks. Keep the parent outcomes open.

For both the issue and the draft, set the GitHub fields and verify them.

- Assign the repository owner and set milestone **Alpha · End-to-end qualification**.
- Add both to **MPX · Product and delivery**. If project access is unavailable,
  record the pending links on #1 for the project maintainer to reconcile.
- Choose one change type (`enhancement`, `bug` or `documentation`), one existing
  `area: …` and one `priority: P0`, `priority: P1` or `priority: P2`.
- Keep one work status. Replace the previous label with `status: planned`,
  `status: active`, `status: review`, `status: blocked` or `status: verify`
  as the work progresses. For a blocker, link the dependency and state
  what will unblock the work. Status labels never establish a passing gate.

## Deliver a change

1. Use an isolated worktree on a topic branch from current main. Make focused
   signed commits. Run the local checks in README and inspect the exact diff.
   Run Gitleaks against both commit history and the source tree before pushing
   through the approved guard. No history rewrites or deletion of remote refs.
2. Open a same-repository draft using the [PR template](.github/pull_request_template.md).
   Explain the choice, alternative, tradeoff and any decision it supersedes.
   Include risks, rollback, full tested SHA, commands, measurements and limits.
   Add `requires-review` for pickup. The independent reviewer claims the
   exact head in a PR comment before starting. One review per head. Use a security-qualified
   reviewer for parsers, native boundaries, new authority and data handling.
   A reviewer never authors the repair. Respond to open findings before a
   further push. Each new head requires fresh checks and approval. Mark the
   prior evidence superseded and update the draft with the new results.
3. Run the five local gates on the exact committed source. Publish only
   observed results for that SHA. The independent reviewer posts a formal
   review through the reviewer App for the same SHA. Resolve every thread
   and fix security issues before Ready. Merge only via the local MPX policy
   after checking base, head, approval and all five statuses again. Keep
   direct main pushes and release operations outside normal development.
4. Recheck the merged tree. Link the PR, merge SHA, results, failures and
   next dependency on the scoped issue and #1. Record device checks, package
   verification and release state separately. Keep #1 open through alpha acceptance.
   Maintain CHANGELOG.md and SemVer. Reserve 1.0.0 for stable. Coordinate
   private testing with server integration. Never publish private prereleases
   or assets here. A merge, build or simulator run alone cannot establish
   a release or device proof.
