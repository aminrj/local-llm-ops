# Lookout: is the method sound, and what to capture for rigorous advisories and papers (2026-12-05)

Basis: Lookout's code and ADRs 0015/0016 (read), 160 commits of history (read for the hunter/KB commits),
read-only queries of the production database on 2026-12-05, and the literature cited at the end.
Numbers marked (DB) come from those queries; nothing here was re-run in a sandbox.

## 1. Verdict

The architecture is sound where it matters most: execution is the oracle (not the model's opinion), probes run
in a no-network, capability-dropped sandbox on a separate runner, images are digest-pinned, published-fix
leads are kept apart from findings, and the owner decides. That is the design the field converged on
(XBOW, AIxCC, CyberGym all validate by running a PoC against vulnerable and fixed builds).

It is not yet rigorous enough to support publication claims. Four things stand in the way, in order of weight:

1. The oracle is weak for the class of lead that produces new findings.
2. Evidence from the 43 drafts so far was not retained, so those findings cannot be re-audited.
3. There is no measured recall or precision with an interval, so "checked-clean" and "found" have unknown meaning.
4. The unit of analysis double-counts (35 draft findings = 25 distinct package versions).

## 2. Does the hunter do what it needs to do?

Hunt outcomes (DB, 327 runs with a decision): 139 closed as not-security, 95 not-reproducible, 17 checked-clean,
75 skipped by gates (51 no-version, 24 no-package), 104 reached a probe, 25 failed (build/start).

| Lead type | Probed (excl. failed) | Reproduced | Draft | Not reproduced | Inconclusive |
| --- | --- | --- | --- | --- | --- |
| Published fix (commit, ghsa, release) | 42 | 11 (26%) | - | 15 | 16 |
| Census (unpatched package) | 62 | 0 | 43 | 12 | 7 |

- Recall on known-vulnerable targets is about 26% (11/42; 95% Wilson interval roughly 15-41%). A miss therefore says
  little. "not-reproduced" and "checked-clean" on a census package must be reported as "not reproduced by this
  tool", never as "not vulnerable".
- All 43 census results are `draft`, i.e. a one-sided test: the marker printed on the vulnerable build and no patched
  control exists (`huntVerdict` returns `draft` when `patchedOutputs === null`). The oracle is a marker string chosen
  by the model and printed by a probe the model wrote. Nothing in the verdict proves the marker is caused by the bug.
- KB pattern hunts (kb_hunts, 266): 139 false-positive (52%), 59 inconclusive, 39 found (15%), 29 checked-clean.
- The owner has reviewed 11 of 47 findings: 4 reported, 7 dismissed. The dismissal notes name the failure modes:
  a static source grep on minified code, a PII classifier mistaken for an SSRF guard, a bind-host check that is not
  an egress guard, and a redirect path already re-validated. So precision of the "draft" stream is roughly a third on a
  sample of 11; far too small to quote, but enough to say it is not high.
- Every census draft but one is CWE-918 or CWE-59 from the same shared vector corpus
  (`guard-corpus.ts`: NAT64, IPv4-mapped, 6to4 and similar), so the stream measures one question, "does this package's
  own validator accept non-canonical forms", across many packages. That is a legitimate and publishable question, but
  it is a measurement study of a bug class, not open-ended discovery, and should be described that way.

The 2026-12-05 commits (reject static-only probes, reachability and severity rules, save executed PoC) answer the
failure modes the owner saw. The pin `102e0ae` says they are deployed. No hunt has run since (the last hunt rows are from
05:03 UTC), so they are unproven in production.

## 3. Data-capture gaps (what you cannot reconstruct today)

| Gap (DB) | Why it matters for an advisory or paper | Fix |
| --- | --- | --- |
| `hunt_runs.stats` for the 43 drafts holds marker, exit codes, image digest, versions; no probe source, no stdout/stderr; `finding_drafts` has only 2 rows for 47 findings | A reviewer or maintainer cannot replay the claim; the 12-05 capture covers new hunts only | Backfill is impossible; re-run the 25 distinct package versions once the new capture is live and keep the artefacts |
| No link from `llm_calls` to `hunt_runs`/`fix_records`; prompts and replies are not stored | Cannot show which model, prompt and sampling produced a plan | Store `hunt_run_id`/`fix_key` on `llm_calls`; hash and archive (content-addressed) the rendered prompt and the raw reply |
| Package identity is `name@version` from the registry at hunt time | Registry content can be unpublished or replaced | Record the npm `dist.integrity` / PyPI sha256 of the tarball analysed, and archive the tarball |
| `fix_records.fix_commit` is null for 1,115 of 2,335 records (48%) | Half the corpus cannot be diff-grounded; selection bias towards well-linked projects | Report the denominator in any paper; add a resolver (OSV `affected.ranges`, GHSA references) before analysis |
| Ground truth: `verdicts` 139 rows, 0 confirmed; `calibration_samples` 20 | No gold set to estimate model or hunter error | See section 4, items 3 and 5 |
| Triage and fix-analysis quality checks are self-referential (publisher CWE agreement, evidence in diff, self-consistency) | They measure agreement and grounding, not truth | Keep them as filters, label a stratified sample by hand and report error with intervals |
| Findings are one row per (package, version, bug label) | Inflates counts: 35 drafts, 25 package versions | Key a finding on (package, tarball hash, sink location); labels become attributes |

## 4. Proposed changes, ranked by value for rigor

1. Make the oracle two-sided and independent of the model. For unpatched packages there is no fixed version, so build
   a constructed control: the same probe run against a minimal reference validator that is known-safe and against one
   that is known-vulnerable (the vector corpus supports this). Require the marker to appear only through the target's
   own exported function (the 12-05 static check is a start; make it an allow-list on the call graph: the probe must
   import the package entry point and call a symbol that the plan names). XBOW's lesson is exactly this: the agent
   supplies evidence, deterministic non-AI code decides, and the validator strictness is a stated precision/recall dial.
2. Replace the model-chosen marker with a canary the harness injects (random nonce per run, produced by the sandbox,
   readable only by the sink). A probe cannot print what it did not obtain.
3. Run the hunter on a labelled calibration set every release of the prompt or model and report recall with an
   interval. Source: published fixes with a known vulnerable/fixed pair (the existing 42 are a start). CyberGym and
   SEC-bench provide the format: PoC must trigger on the pre-patch build and not on the post-patch build.
4. Re-run determinism: three runs per build with the nonce changing, report agreement; record wall time, image digests
   and exit codes (the 12-05 capture already stores stage timings).
5. Hand-label a stratified sample (for example 60 census drafts, 60 triage verdicts, 60 fix analyses), two labelers or
   one labeler twice, and publish Cohen's kappa and the error rate of each stage. This is the single largest gap
   between "pipeline output" and "result a reviewer will accept".
6. Pre-register each study question before looking at results (bug class, population definition, inclusion rule,
   metric). The census currently selects packages by detector hit, which is fine for prevalence among detected
   packages and wrong for prevalence in the ecosystem; state which one a claim is.
7. Report the full funnel with denominators (scanned, detected, planned, probed, reproduced, owner-confirmed,
   maintainer-confirmed, fixed). Maintainer confirmation, not sandbox output, should be the headline precision.
8. Stop counting drafts as findings in any statistic. Add a terminal state `maintainer-confirmed` with the maintainer's
   reply linked, and let only that state feed the dataset.
9. Disclosure hygiene: record the report date, the channel, the maintainer's acknowledgement and the fix date per
   finding (the schema has fields for it). Current norms are tightening (Project Zero moving from 90+30 to 90 days
   flat, then 60 and 30; Anthropic using 30/45 days; curl dropping its bounty over AI-generated reports), so volume
   should be paced and every report human-reviewed with a working PoC and a suggested fix.
10. Model hygiene for reproducibility: log model file hash, llama.cpp build, sampling settings and effort per call.
    `llm_calls.settings` already has the profile; add the weights hash and server build.

## 5. Literature and field practice

- Execution-validated PoC as ground truth: [CyberGym](https://arxiv.org/html/2506.02548v2) (1,507 vulnerabilities,
  PoC must work pre-patch and fail post-patch; agents found 35 zero-days), [SEC-bench](https://arxiv.org/pdf/2506.11791),
  [CVE-Bench](https://arxiv.org/html/2503.17332v4) (best agent 13% on critical web CVEs; standardised attack graders).
  Lookout's 26% on known fixes sits in the same range, which supports that the numbers are plausible, not that the
  tool is good.
- Deterministic validation to control false positives: [XBOW at Black Hat 2025](https://i.blackhat.com/BH-USA-25/Presentations/US-25-Dolan-Gavitt-AI-Agents-for-Offsec-with-Zero-False-Positives-Thursday.pdf),
  [VulAgent (ACL Findings 2026)](https://aclanthology.org/2026.findings-acl.928.pdf), [FuzzingBrain](https://arxiv.org/html/2509.07225v1).
- Dataset label noise and duplication: [PrimeVul](https://arxiv.org/html/2403.18624v2) (F1 of a 7B model fell from
  68% on BigVul to 3% on PrimeVul after de-duplication and relabelling). Relevant to Lookout's fix KB, which labels
  fixes automatically and counts one fix per advisory.
- MCP security landscape for related work and baselines: [1,899-server study](https://arxiv.org/pdf/2506.13538v2),
  [weakness-focused study](https://arxiv.org/pdf/2603.10194), [ecosystem study of 67k servers](https://arxiv.org/html/2510.16558v1),
  [MCP vulnerability dataset](https://arxiv.org/pdf/2611.11104). I did not find a prior npm census that reports
  per-class counts for SSRF and path traversal, so a well-controlled one would be novel; I could not check these
  papers' full text.
- Disclosure and maintainer load: [Anthropic CVD timelines](https://www.anthropic.com/news/coordinated-vulnerability-disclosure-timelines),
  [Project Zero change](https://www.schneier.com/blog/archives/2025/08/google-projec=), [curl's policy](https://curl.se/dev/security.html).
  Search snippets only; read the primary pages before citing dates.

## 6. Not verified

- I did not read the runner code (`apps/runner`) or run any probe; sandbox isolation claims are from ADR 0015.
- I did not inspect the stored probe outputs for the 2 `finding_drafts` rows, or the 7 dismissed findings beyond their notes.
- The precision estimate rests on 11 reviewed findings.
- The literature points come from search snippets; no paper was opened in full.
