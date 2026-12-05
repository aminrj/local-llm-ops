# Lookout on Qwen4-35B-A3B vs Qwen3.8-27B (2026-12-05)

Evidence: Lookout's own tables (read-only) and two `llm-eval` triage runs of 40 signals each.
Raw outputs are in the session scratchpad; the numbers below are copied from them.

## Is Qwen4 improving Lookout?
- Speed, yes. Triage at the production profile (effort low), same sample size:
  Qwen4 1041 GPU-s (median 26.6 s/call, 2126 tok) vs Qwen3.8 1578 GPU-s (38.1 s, 1856 tok): 34% less GPU time.
  Production calls on Qwen4 (35 triage, 11:17-11:45Z): 100% valid, median 33 s slot time.
- Reliability, no regression seen: 40/40 valid on both models, 0 cut-offs. Qwen3.8 needed 1 repair, Qwen4 0 at low.
- Quality of fix analysis: NOT determined. Only 6 Qwen4 fix_records exist (1 accepted, 5 flagged, consistency check 0/6)
  against 1147 on Qwen3.8 (41% accepted, consistency pass 11-45% by family). n=6 proves nothing either way.
- llm-eval's agreement-with-production is a mixture of both models' verdicts here, so it is not a cross-model accuracy number.

## Bottlenecks on Qwen3.8 (7 days)
1. GPU availability: 12.7k of 19.4k calls were 502s while the GPU was on the desk. Fixed in Lookout on 12-03 (aaf03ad); 8 since.
2. Dispatch, not model speed: on a fully available day (12-04) both slots were 95-100% busy 00-06Z, then ~40% busy from 15Z
   with ~1070 records pending. KB batch is 4 per 5-min tick. A faster model makes this worse: expect idle slots.
3. Decode is 85-92% of slot time at ~40 tok/s; roughly 70% of fix_analysis output tokens are thinking.
4. Prompt cache: 4% of fix_analysis prompt tokens (8.2k avg, ~8 s prefill each); recheck 17%.
5. Waste: hunter_plan 13.5% of its GPU time lost to invalid/cut-off (8192 max_tokens); fix_analysis 3.4% schema-length invalids.
6. Effort high/medium buys nothing: Qwen4 high +44% GPU for agreement 37/40 vs 36/40; Qwen3.8 medium +28% GPU, same 38/40.

## Recommendations (all outside this repo; owner decisions)
- Keep Qwen4 as the assistant model for Lookout; keep triage effort low.
- Raise LOOKOUT_KB_BATCH_SIZE (deploy/overlays/homelab) from 4, e.g. 6-8, so the faster model keeps both slots fed; watch queueing.
- Change hunter_repair effort from medium: Qwen4's template rejects it (verified offline). Use low or high.
- Raise hunter_plan max_tokens above 8192 or lower its effort to cut the cut-offs.
- Let fix_analysis_recheck reuse the analysis prompt prefix (cache 17% -> higher saves ~8 s prefill per call).
- Optional: AGENT_SPEC=draft-mtp AGENT_MMPROJ_OFFLOAD=0 in ~/.config/llm-agent/arbiter.env. Not measured at Lookout depth (B2 skipped).
- Re-run `window.sh` after ~200 Qwen4 fix_records to compare accepted rate and the consistency check before calling quality equal.
