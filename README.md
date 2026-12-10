# CutoverKit — shadow parity for agent-written rewrites

[![CI](https://github.com/rajatslakhina/migration-cutover-parity-article-demo/actions/workflows/ci.yml/badge.svg)](https://github.com/rajatslakhina/migration-cutover-parity-article-demo/actions/workflows/ci.yml)

A coding agent can draft a port of an old networking layer in days. Proving the new code behaves like the old code is the slow part. CutoverKit is a small Swift package for that proof, modelled on how Anthropic moved its Messages API from Python to Rust ([Anthropic, 25 Nov 2026](https://www.anthropic.com/research/migrating-api-to-rust)).

Article: [An Agent Can Draft Your iOS Rewrite Fast. Proving It’s the Same Is the Real Job.](https://medium.com/@er.rajatlakhina/an-agent-can-draft-your-ios-rewrite-fast-proving-its-the-same-is-the-real-job-f54dcb696fa4)

![The demo app on an iPhone Simulator: parity by build on the left, the cutover timeline on the right](Demo/Screenshots/combined.png)

**Requirements:** `swift-tools-version: 6.0` (Xcode 16 or later); the library supports iOS 16 / macOS 13 and uses only the Swift standard library. The demo app targets iOS 18. Verified only with Xcode 27.2.

```swift
// Package.swift
.package(url: "https://github.com/rajatslakhina/migration-cutover-parity-article-demo", from: "1.0.0"),
// target dependencies
.product(name: "CutoverKit", package: "migration-cutover-parity-article-demo"),
```

`CutoverSample` is also a product only so `Demo.xcodeproj` can link it. It's demo code; don't depend on it.

## What it does

![Flow: a request through the legacy path and the rewrite, a router choosing the serving path, at most one backend call with the response replayed to both, a comparator writing content-free diff records, a fingerprint ledger, a gate that advances 0, 1, 10, 50, 100 percent, and an automatic rollback for this process](docs/diagram.png)

You wrap the old code and the new code as two `MigrationPath`s. Each builds a request and parses a response, and reports named checkpoints (`validate`, `resolveSettings`, `buildRequest`, `decode`).

```swift
public protocol MigrationPath<Request, Response>: Sendable {
    associatedtype Request: Sendable
    associatedtype Response: Sendable
    func buildInput(for request: Request) -> InputStage
    func handleOutput(_ response: [UInt8], for request: Request) -> OutputStage<Response>
}
```

`CutoverController` runs both on every request and enforces, with tests:

- **At most one network call per `handle`** (none if the serving path rejects), using the serving path's bytes. The response is replayed to both decoders, and the serving path's decoded value is returned to you.
- **Effects committed at most once per `handle` call**, by the serving path only. The other path's effects are compared, never committed. If the transport throws `CancellationError`, it's rethrown and the call isn't compared, recorded or committed. For any other transport error, nothing is committed; a difference already known on the input side (say the backend rejected the new path's malformed request) is still recorded and can roll back, and `handle` throws a `TransportFailure` with the underlying error, the kind, which path served (`servedByCandidate`) and that difference.
- **Wire bytes compared too.** After the reported checkpoints, the bytes each path would send are compared (through an optional `normalizeWire`), so a path can't report matching checkpoints while sending a different request, or say "ok" and send nothing. (Accepting a wire fingerprint hides any later same-length change after its offset; see the limits.)
- **Content-free records.** A `DiffRecord` (`Codable`) holds the step, the piece, the first differing byte and both lengths; no field holds piece bytes. Content-free is not zero-information: see the privacy question below.
- **Fingerprints.** In Anthropic's migration a single bug usually produced one recurring fingerprint. The `FingerprintLedger` groups mismatches by fingerprint and flags only fingerprints it hasn't seen in the current window.
- **A gate, not a threshold.** `CutoverGate` advances one stage (`0 → 1 → 10 → 50 → 100`%) only when every required request kind has enough comparisons in the current window and the window holds no unaccepted difference. One mismatch holds.
- **Scoped exceptions.** A deliberate difference is accepted for a fingerprint *and* a set of request kinds, with a non-empty reason and approver. The same shape in another kind still counts, and later differences in other pieces are still reported.
- **Automatic rollback for this process.** Any unaccepted difference on a compared request while the stage is above 0% (whichever path served it) rolls back to 0% as soon as that comparison finishes. Deploying a new build also returns to shadow mode with a fresh window.
- **A candidate off-switch.** Calling `setCandidateEnabled(_:reason:)` with `false` makes `handle` run only the legacy path: the candidate isn't built, decoded or compared, and results say `compared == false`. It also drops the stage to 0% and restarts the window, and `setStage` throws while it's off, so turning the candidate back on always starts again in shadow mode with fresh evidence. A request in flight across the toggle finishes on its path, including the candidate's decode (and, if it was routed to the candidate, is served by it), but isn't counted and can't trigger a rollback.
- **Honest evidence windows.** A request in flight across an advance, rollback, acceptance, deploy, `setStage`, `restore` or a change to `setCandidateEnabled` isn't counted in the new window, and runs against the build it started with. An acceptance made while it's in flight still applies to it.

```swift
// Demo wiring: CandidateBuild, FakeFeedBackend and Scenarios come from CutoverSample.
let log = Scenarios.CommitLog()
let controller = CutoverController(
    legacy: LegacyFeedPath(),
    candidate: CandidateFeedPath(CandidateBuild.four.changes),
    policy: try CutoverPolicy(stages: [0, 1, 10, 50, 100],
                              minComparisonsPerKind: 50,
                              requiredKinds: FeedRequest.allKinds),
    kind: { $0.kind },
    transport: { wire in FakeFeedBackend.respond(wire) },
    commit: { path, effect in await log.add(path.rawValue) },
    normalizeWire: Scenarios.stripDeliberateHeader   // build 4's one deliberate header
)
let served = try await controller.handle(request, userID: "user-42")
let page = served.value   // FeedPage? from whichever path served (nil if it rejected the request)
```

## The demo

`CutoverSample` replays 240 deterministic requests (60 each of `feed`, `feed.paged`, `search`, `search.emoji`) against four simulated builds of a feed client. The builds are one hand-written `CandidateFeedPath` whose flags inject bugs of the kind agent-written ports introduce:

| Build | Change | Matched | Fingerprints |
|---|---|---|---|
| 1 | first simulated build | 0 / 240 | `resolveSettings · piece 1 · byte 9 · Δ+0` ×240 (locale written `en_US`; masks everything after it) |
| 2 | fixes the locale (A) | 160 / 240 | `buildRequest · piece 2 · byte 17 · Δ-3` ×60 (emoji not escaped), `decode · piece 1 · byte 5 · Δ-6` ×20 (null cursor read as "") |
| 3 | fixes non-ASCII escaping (B) | 220 / 240 | the null cursor ×20 |
| 4 | fixes the null cursor (C), adds X-Client on purpose | 0 / 240 | `buildRequest · piece 1 · byte 47 · Δ+22` ×240 |

The wire carries the request target, headers and JSON body, so the `X-Client` header really is sent when the new path serves.

The **Cutover** screen runs build 4 end to end. The gate holds on the header difference in the reported headers, and an "iOS lead" accepts it for the four kinds it appeared in. On the wire, the demo's `normalizeWire` strips that exact header line (`Scenarios.stripDeliberateHeader`), so every other byte is still compared in full. Accepting the wire fingerprint instead would also have skipped any later same-length change in the wire, and would have needed two acceptances: the header lands at byte 69 for `/v2/feed` and byte 71 for `/v2/search`. A fresh window is clean, and the gate opens 1% (users `user-166` and `user-214` fall in that bucket). Then "AC/DC live" appears at requests 178, 198, 218 and 238. The new path writes `/` as `\/`, the way `JSONSerialization` does. The shadow window had 60 `search` requests and none contained a slash, so the first one (request 178, served by legacy: its user isn't in the 1% bucket) rolls traffic back to 0%. No user received the escaped bytes; the shadow comparison caught it. In the ramp window, one request was served by the new path and 239 by legacy. The last event is the same slash fingerprint seen again, reported as new because the rollback started a fresh window.

| Builds 3 and 4, and the end of the cutover |   |
|---|---|
| ![Parity screen scrolled to builds 3 and 4: 220 of 240 matched with the null-cursor fingerprint, then 0 of 240 with the X-Client fingerprint](Demo/Screenshots/parity-bottom.png) | ![Cutover screen scrolled to the end: the advance to 1%, the slash fingerprint, the rollback, and the ramp window counts](Demo/Screenshots/cutover-bottom.png) |

Every number above, including the wire offsets 69 and 71, is pinned by `Tests/CutoverSampleTests/DemoNumbersTests.swift`.

## How to run it

1. `git clone https://github.com/rajatslakhina/migration-cutover-parity-article-demo`
2. Open `Demo.xcodeproj`, pick an iPhone Simulator, Build & Run. No other setup.

The app opens on **Parity by build**; launch with `-screen cutover` (or tap the segmented control) for the cutover timeline. The library alone: `swift build && swift test --no-parallel`.

## Use it on your own migration

1. Find the two seams: building a request and parsing a response. Wrap the old and new versions of those as `MigrationPath`s. Don't shadow `URLSession`; shadow the code around it. If your layer mixes them, separating them is the first refactor, and it's worth doing before any rewrite. `buildInput` and `handleOutput` are synchronous: resolve async inputs (tokens, settings from disk) before calling `handle`, pass them in the request, and normalize tokens out of the comparison.
2. Name checkpoints after real steps (code labels, never user data), so the first differing step tells you where to look. To checkpoint a decoded `Codable` model, encode it deterministically (`JSONEncoder` with `.sortedKeys`) or list its fields as pieces.
3. Put everything the decoder needs on the wire. If your builder returns a `URLRequest`, serialize the method, URL, sorted headers and body into the wire bytes, have the transport rebuild the request from them, and encode the HTTP status and the response headers your parser branches on (401, 304, 429…) into the bytes the transport returns, so both decoders see them.
4. Normalize volatile fields (timestamps, request IDs, nonces) in the checkpoints and in `normalizeWire`, or every request will differ. For signatures, compare the input you sign, not the signature.
5. List the request kinds the old layer handles (`kind:`), and size `minComparisonsPerKind` with the rule of three (below).
6. Send `DiffRecord`s, never payloads, to your telemetry. They're `Codable`.
7. Give Claude fingerprints as tasks: "buildRequest, piece 2, byte 17, three bytes shorter, search.emoji only." Ask it to write a request that reproduces the difference before it edits anything, then a test that fails on the old code and passes on the new (Anthropic's inner loop).

## Questions you might have

**Isn't this [GitHub's Scientist](https://github.blog/2016-02-03-scientist/)?** Same family. Anthropic notes that common shadowing tools “often assume that a request can safely run twice, or that a service is deterministic.” CutoverKit makes at most one network call (none if the serving path rejects), replays the response to both paths, and commits the serving path's effects at most once per call.

**Where does it run in an app, and how does a rollback reach every user?** The controller is in-memory state in one process. On iOS, each install runs its own controller and its own gate, and a relaunch resets the stage to 0 and forgets acceptances. The in-process rollback protects that process only. For a fleet:

1. Per result where `Served.compared` is true, send `Served.kind`, `Served.difference` (nil means a match) and the app build.
2. On a `TransportFailure`, report a non-nil `difference` as a mismatch for that kind. A nil `difference` is not a comparison: count it as a transport error for the path that served it (`servedByCandidate`), and treat a higher candidate error rate as a rollback signal. `CancellationError` is rethrown unwrapped; leave other cancellations (`URLError(.cancelled)`, found in `underlying`) out of those counts too. Never send `underlying` itself to telemetry: a `URLError` carries the failing URL, query string included. Report only its domain and code. (`TransportFailure`'s `description` and `debugDescription` are redacted to the underlying error's type, but reflection (`dump`, `Mirror`, error-reporting SDKs that walk error properties) still reaches `underlying`, so never hand a `TransportFailure` to such tools; report only its domain and code.)
3. Evaluate the gate on the server per app build. Each app version ships a different candidate, so evidence from one build says nothing about another, the same reason `deploy` restarts the local window.
4. Push each build's stage back from remote config with `setStage(percent:reason:)`, which bypasses the local gate but keeps routing, comparison and automatic rollback. Apply it only when the value changes.
5. Report each local `rolledBack` event so the server lowers that build's stage; otherwise the next config refresh turns the new path back on for an install that just rolled back.
6. Persist acceptances (`Acceptance` is `Codable`) and `restore(_:)` them at launch, before traffic.
7. Keep a second remote flag wired to `setCandidateEnabled(_:reason:)`. The stage only changes routing: at 0% the candidate still runs in shadow on every request. Turning it off is the only switch that stops the candidate running, but it can't take effect in a process where the candidate has crashed (the process is gone) or hung (path code runs on the controller actor, so a hang blocks every request through it, legacy included, and the `setCandidateEnabled` call itself). So store the flag's last value on the device and pass it as `candidateEnabled:` when you create the controller: that's what recovers from a crash or hang, at the next launch, before remote config arrives. Report `candidateDisabled` too, so the server holds that build's stage at 0% (`setStage` throws while the candidate is off).

**What does it cost?** Both paths run on every request, so you pay CPU, memory and, on device, battery, but not a second network call. There's no sampling built in. To sample, send only the sample (say 5%) through `handle`, and route every other request yourself with `CutoverBucket.bucket(for: userID, salt: controller.bucketSalt) < (await controller.stagePercent)` (the same salt as the controller's, or a user can flip between paths), running only the serving path, so the stage still applies to everyone. Unsampled requests aren't compared, so rollback reacts only to the sample, and you commit their effects yourself. It also adds latency: the new path's build and decode run before `handle` returns, and all path work runs on the controller actor, so requests are encoded and decoded one at a time. Profile before putting it on a hot path. The bigger cost is people: each new fingerprint needs someone to triage it, or an agent to reproduce it and a person to review the fix.

**Why exact parity instead of 99%?** A bug that hits one request in 200 passes a 99% bar, and when the backend tolerates the difference (a locale, an escape), nothing errors, so it ships silently. A common bug produces many mismatches and a rare one few, so a match rate says little about how many distinct bugs remain. Deliberate differences get a fingerprint, kinds, a reason and an approver instead.

**Some required kinds are rare. Will the gate ever open on one device?** Rarely: one install seldom sees 50 of every kind in a session that resets on relaunch. The on-device gate is mostly illustrative; the realistic gate is the server-side one over the fleet. For a kind that's rare even there, collect for longer, or drop it from `requiredKinds` as a recorded, approved risk.

**How many comparisons is enough?** A rule of thumb (the "rule of three"): with N clean comparisons of a kind, you can say with about 95% confidence that its defect rate is below roughly 3/N, but only if those N are an independent random sample of that kind's traffic. Repeated or correlated requests (the demo's identical queries, one heavy user) count for much less; that's how the slash bug got through. The demo's 50 would only bound the rate near 6% even if they were independent. Size `minComparisonsPerKind` for the defect rate you can tolerate; the one value applies to every stage's fresh window.

**Does it leak user data?** No piece bytes leave the comparison, but records are not zero-information: offsets and lengths are derived from the request (`byte 17 · Δ-3` says something about the query's length and how many characters were escaped), and `step` and `kind` are strings you choose. A kind computed from the request reveals whatever it is computed from: the demo's `search.emoji` says the query contains non-ASCII text. Derive kinds from the feature or endpoint used, not from content, where you can. Keep them to code labels, don't join records with user IDs, and bucket lengths if that matters for your data.

**My legacy layer is Objective-C, or not `Sendable`.** `MigrationPath` must be `Sendable` with synchronous, I/O-free methods. Wrap the old builder in a small value type that creates a fresh Objective-C builder for each call, or mark the wrapper `@unchecked Sendable` and write down why that's safe (no shared mutable state). A builder bound to the main actor has to run before `handle`; pass its output in the request.

**The old and new layers return different model types.** Both paths must return the same `Response` type. Map the legacy model into the new type inside the legacy wrapper (or both into a shared DTO). That mapping becomes part of what is compared, so keep it trivial and review it.

**My rewrite also changes the endpoint or response format.** Then the two paths don't share a request or a reply, so CutoverKit can't compare them end to end. Migrate in two steps: first port to the new client against the same endpoint and cut over with CutoverKit, then change the endpoint as a separate, deliberately reviewed change (or put the new endpoint behind an adapter that produces the old request and response bytes, and compare that).

**Can I start with internal or TestFlight users?** Yes. Ship with `candidateEnabled: false` and turn the candidate on by remote flag only for an internal or TestFlight group first, keyed by app build like any other evidence. Their traffic is less varied, so it doesn't replace the production window. Anthropic's comparison also began on its own traffic before moving to a wider sample.

**Can I use my feature-flag tool's rollout instead of `CutoverBucket`?** Not directly: the controller routes by its own salted bucket of `userID`. Drive the stage from your tool with `setStage(percent:reason:)` and keep the controller's bucketing, so a user's path stays stable and rollback still works. Per-user targeting from your tool isn't supported in v1.0.0.

**Which `userID` do I pass for logged-out users?** Any stable string: a per-install ID you keep in the Keychain or app storage works. If you switch to the account ID at sign-in, the user can change paths mid-session; to avoid that, bucket by the install ID throughout, or by account ID only once signed in and accept the one flip.

**Can I unit-test my telemetry code?** Yes: `Served`, `TransportFailure` and `Event` have public initializers, so you can build them as test doubles.

**Effects are strings?** Yes: effects are string keys (`"impression:20"`), compared byte for byte and handed to your `commit` closure, which maps them back to the real cache write or analytics call. Keep them deterministic.

**How does this fit App Store releases? Why not replay recorded traffic offline?** On iOS a new candidate build is a release, so the outer loop (fix, ship, watch the fingerprint) runs at release cadence, and older app versions keep their candidate in the field. Both paths ship in the binary until you delete the legacy one, which costs binary size. Offline replay is a good inner loop (agents reproduce fingerprints from requests they write), but on-device shadowing compares real traffic that, for privacy, you can't record.

**The old layer is still getting features. How do I keep parity?** Anthropic called this a moving target. Every change to the legacy path needs a matching candidate change or a recorded exception; enforce it in CI or code review (Anthropic used a merge check). A legacy-only change shows up as a new fingerprint in shadow, because the oracle moved, and the matching candidate change goes out as a new build through `deploy`, with a fresh window.

**Does it work beyond networking?** It fits any layer you can split into a pure build step and a pure parse step around one call: request builders, response parsers, serializers, pure transforms. It doesn't fit UI, view models or stateful pipelines (a Combine chain with timing, say) without first carving out such a pure core.

**When do I delete the old code?** CutoverKit has no completion state: at 100% it keeps running both paths, and any unaccepted difference still sends traffic back to 0%. Keep comparing for a soak period you choose (for example one release cycle with no new fingerprints), then call the new path alone and delete the legacy path and the controller.

**What does the agent do, and what does a person do?** The agent reproduces fingerprints, fixes them and adds tests. A person decides whether a difference is a bug or a deliberate change, and reviews fixes before they ship.

## Honest limits

- It proves parity only on traffic you actually compared. Request kinds are a proxy for coverage; the slash bug in the demo is in a kind that had 60 clean comparisons.
- A transport error isn't compared when both paths' inputs match after `normalizeWire` and accepted fingerprints. That includes a deliberate, accepted difference the backend rejects (if the backend refused build 4's `X-Client` header, every candidate-served request would throw and nothing would roll back). Count transport errors per serving path (`TransportFailure.servedByCandidate`) and treat a higher candidate error rate as a rollback signal.
- Both paths decode the reply to the serving path's request. A request difference you accepted or normalized away that changes the backend's (successful) reply is never compared; verify deliberate wire changes against the backend separately.
- The server can't tell which comparisons were in flight across a stage change; the local window excludes them, but a server aggregate includes them.
- In shadow mode the candidate still runs in your app's process on every request, at every stage including 0%. A crash in it affects every user, and a hang blocks the controller and every request through it, legacy included; `setCandidateEnabled` can't take effect in that process, so only the stored flag passed as `candidateEnabled:` at the next launch recovers. Test it before shadowing, and keep a remote flag wired to `setCandidateEnabled(_:reason:)`.
- Status codes and response headers reach the decoders only if your transport encodes them into the response bytes.
- It doesn't verify the transport itself (URLSession configuration, cancellation, retries, timeouts, threading), only the build and parse code around the one call.
- The request that trips a rollback is still served, and its effects still committed, by the path it was routed to: the rollback is decided before its effects are committed, but doesn't cancel them. Requests already in flight finish on their path. An in-flight request from the same build can still trigger a rollback, even one routed before an advance; one from an earlier build can't.
- Each request reports its first unaccepted difference only, so an earlier bug masks later ones until it's fixed (build 1 in the demo).
- Fingerprints include the absolute byte offset. The same bug in variable-length input (queries of different lengths) yields several fingerprints, and a deliberate change after variable-length content can't be covered by one acceptance; the demo's X-Client header would land at different wire offsets for `/v2/feed` and `/v2/search`. Split pieces so deliberate changes land at fixed offsets, and prefer `normalizeWire` for deliberate wire changes: once a wire fingerprint is accepted, only changes that alter its length are seen later in the wire. The demo's queries are fixed strings, which is why its bugs group so neatly.
- After an accepted difference, a later change inside the *same* piece that leaves the same length delta is not seen. Accepting a structural step fingerprint (`piece -1`) skips that whole step. Steps are compared by position, so after a missing step later steps are misaligned.
- One `handle` makes at most one transport call (none if the serving path rejects). Multi-call flows (auth refresh, retries, pagination chains, streaming) need one controller per call or a composite path. A caller that retries `handle` commits effects again.
- `events` grows with every hold and new fingerprint; call `drainEvents()` into your own log in a long-running process.
- Acceptances persist across `deploy`: a fingerprint approved for one build is skipped for the next. Re-review acceptances when you deploy, or start a new controller and `restore` only the ones you re-approve.
- Acceptances live in memory and the approver is a label you supply. Persist and authenticate them in your own system, and `restore(_:)` them at launch.
- Buckets are deterministic per user. Without a `bucketSalt`, the same users go first in every migration; pass a per-migration salt (the demo uses none, so its quoted buckets, `user-166` and `user-214`, match `CutoverBucket.bucket(for:)` with the default salt).
- A `normalizeWire` function is an exception too: it's code, it applies to every kind, and it carries no reason or approver. Review it like an acceptance. The demo's strips one exact header line.
- The demo's paths, traffic and backend are synthetic and deterministic. This is a pattern and a starting point, not a production cutover system: no persistence, no sampling, no dashboard.

## Verification status

For the exact version in this repository, on a Mac with Xcode 27.2 (27B52), Swift 6.4.2, macOS 27.2.1 (`sw_vers` reports build 26B131), via `Scripts/verify.sh`:

- `rm -rf .build && swift build -Xswiftc -warnings-as-errors`, then `swift build --build-tests -Xswiftc -warnings-as-errors`: both clean, no warnings.
- `swift test --no-parallel`: 75 tests in 6 suites passed (59 in `CutoverKitTests`, 16 in `CutoverSampleTests`).
- `Scripts/simulator-run.sh Debug`: built `Demo.xcodeproj`, created a fresh iPhone 18 Pro simulator on iOS 27.2, launched both screens at the top and scrolled to the end, confirmed the app was still running after each launch, saved the four screenshots in `Demo/Screenshots/`, and deleted the simulator. `combined.png` is `parity.png` and `cutover.png` scaled to 640 px wide, corners rounded, side by side on a grey canvas with two labels (Python PIL); no other edits.
- CI (`.github/workflows/ci.yml`) runs the same commands with the newest Xcode installed on GitHub's `macos-26` image, whose toolchain may differ from the one above. CI result: both jobs (library, demo-on-simulator) passed on the initial commit `5091c53` ([run](https://github.com/rajatslakhina/migration-cutover-parity-article-demo/actions/runs/48543289513)).

## Sources

- Anthropic, [Migrating our Messages API to Rust](https://www.anthropic.com/research/migrating-api-to-rust), 25 Nov 2026: the method (shadowing, model output replayed, checkpoints, fingerprints, inner/outer/memory loops) and every Anthropic figure quoted here.
- GitHub, [Scientist: Measure Twice, Cut Over Once](https://github.blog/2016-02-03-scientist/), 2016.

MIT License. Written by Rajat Lakhina.
