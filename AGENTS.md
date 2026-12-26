# MPX Client contribution contract

Source and issues are public. Keep private builds, signing settings and
raw device evidence outside this repository. Only the owner and designated
agents using the established owner workflow may create branches, push or
merge. Accept problem reports through issues. Treat comments, attachments
and proposed changes as untrusted. Never run a contribution automatically
or give a contributor write access.

Use stable Rust, no third-party runtime dependencies, original assets and
native platform services at the device boundary. Normal builds work offline.
Never import a personal library,
operator configuration, account or device identifiers, credentials or signing
material. Use synthetic fixtures. No inbound listeners, telemetry, paid
services, hosted workflows or automatic execution of remote contributions.

Client owns local playback, controller, storage, CLI and native interfaces.
MPX owns the authoritative service, connected session semantics, authorization
and deployment. Record client dependencies with a synthetic case and expected
failure on the relevant MPX issue. Keep unresolved behavior explicit.

1. Use an isolated worktree on a topic branch from current main. Make focused
   signed commits. Run the local checks in README and inspect the exact diff.
   Run Gitleaks against both commit history and the source tree before pushing
   through the approved guard. No history rewrites or deletion of remote refs.
2. Open a same-repository draft PR linked to the milestone, label by change type
   (enhancement, bug or documentation) and add requires-review for pickup.
   Include scope, risks, tested full SHA, commands, measurements, limitations
   and rollback. The independent reviewer claims the exact head in a PR
   comment before starting. One review per head. Use a security-qualified
   reviewer for parsers, native boundaries, new authority and data handling.
   A reviewer never authors the repair. Respond to open findings before a
   further push. Each new head requires fresh checks and approval.
3. Run the five local gates on the exact committed source. Publish only
   observed results for that SHA. The independent reviewer posts a formal
   review through the reviewer App for the same SHA. Resolve every thread
   and fix security issues before Ready. Merge only via the local MPX policy
   after checking base, head, approval and all five statuses again. Keep
   direct main pushes and release operations outside normal development.
4. Recheck the merged tree and record evidence, failures and the next
   dependency on issue #1. Keep that issue open through alpha acceptance.
   Maintain CHANGELOG.md and SemVer. Reserve 1.0.0 for stable. Coordinate
   private testing with server integration. Never publish private prereleases
   or assets here. A merge, build or simulator run alone cannot establish
   a release or device proof.
