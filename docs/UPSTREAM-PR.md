# Upstream proposal: live preview for custom OpenAI-compatible models

Status: **not sent.** The owner decides whether to send it.

**Read this first.** Upstream `CONTRIBUTING.md` says: "As of now, this project is not accepting
pull requests." So a PR would probably be closed. The better route is a **feature request issue** on
Beingpax/VoiceInk that links to the branch in the fork. The text below works as the issue body. It
also works as a PR body if upstream starts taking PRs again.

- Branch to propose: `bderenzi/VoiceInk:custom-endpoint-live-preview` (three commits on top of v2.27:
  `f5d888e4` the feature, `fe75afff` an opt-in integration test, `34e99814` the slow-endpoint
  self-check). It has only the generic feature. It does **not** contain the `acompa` branch
  (bundle id, signing, Sparkle off), and that must never go upstream.
- Licence: VoiceInk is GPLv3. The fork is public, so the source is available.

---

## Title

Live preview for custom OpenAI-compatible transcription models (opt-in, turns itself off on slow endpoints)

## Body

**Problem.** Custom transcription models (AI Models → Custom → Custom Transcription Models) use a
batch-only API, so VoiceInk never shows a live preview for them. More and more people run a local or
LAN server with the OpenAI `POST /v1/audio/transcriptions` shape, for example Parakeet or Whisper on a
home server, shared by several apps. Such a server can answer a few seconds of audio in about 0.1 s,
which is fast enough for a live preview. But today the only way to get a preview is to load a model
inside VoiceInk. That means a second copy of the same model in memory (about 0.5 GB for Parakeet v3
on the ANE).

**Change.** A per-model **"Live preview"** toggle in the custom model editor. It is off by default,
and models saved before this change decode with it off.

When it is on:

- A preview-only `StreamingTranscriptionProvider` (`CustomEndpointPreviewStreamingProvider`)
  re-uploads the recent audio window to the same endpoint on a fixed cadence (default 1 s, up to 12 s
  of audio). It sends it as a 16 kHz mono WAV.
- It asks for `response_format=verbose_json` with `timestamp_granularities[]=word`. It stitches the
  passes with the existing `WordAgreementEngine`, the same logic that the on-device Parakeet preview
  uses (`CustomEndpointPreviewStitcher`). When the unconfirmed span grows past the window, the older
  half is frozen, so each request stays small.
- If the server does not return word timings, or rejects `verbose_json` (400/415/422), it falls back
  to showing the transcript of the recent window only.
- At most one request is in flight. Ticks that come due during a slow request are skipped. After
  5 failures in a row, the preview pauses for that recording. Preview errors never reach the user.
- **Self-check for slow models.** Some models (for example Whisper-style models that always process
  a 30 s window) take seconds per request, however short the audio. `CustomEndpointPreviewPacer`
  measures each request. The interval becomes `max(configured, 1.5 × smoothed latency)`, so it
  stretches while the endpoint is slow and comes back to the configured value when it is fast again.
  If 2 requests in a row take longer than 3 s (a timeout counts too), the preview turns itself off for
  that recording and logs why. The toggle text tells the user this. One slow request, such as a cold
  start, is tolerated.
- On stop, `stopDisposition` is always `.useBatchFallback`. So the **final transcript is the same
  single full-recording upload as today**, and dictionary, replacements and enhancement are unchanged.
- The toggle text warns that each preview is a separate request. On paid APIs that costs money, so the
  feature is aimed at fast or self-hosted servers. Interval, window and slow threshold can be tuned
  with `defaults write` (`CustomEndpointLivePreviewInterval`, `CustomEndpointLivePreviewWindowSeconds`,
  `CustomEndpointLivePreviewSlowThreshold`).
  There is no UI for them, and the values are clamped.
- Backups carry the new field (it is optional, so older backups still import).

**Files.** 12 files, +921/−20. The new files are the provider, the stitcher and the pacer, plus
`Tests/VoiceInkTests/CustomEndpointLivePreviewTests.swift` and `CustomEndpointPreviewPacerTests.swift`.
The tests cover the WAV header, the stitcher confirming and sliding, a silent pass, legacy decode
defaulting to off, the round trip, and the pacer (back-off, recovery, turning off after two slow
requests, a fast request resetting the count, the clamped setting), without any network. An opt-in integration test
(`CustomEndpointLivePreviewIntegrationTests`, skipped unless `VOICEINK_PREVIEW_TEST_URL` and
`VOICEINK_PREVIEW_TEST_WAV` are set) streams a 62 s WAV through the provider against a real server and
checks that partials arrive.
`OpenAICompatibleTranscriptionService` is refactored so that the full upload and the preview window
share one request builder. The full upload sends the same request as before.

**Tested with** [macos-speech-server](https://github.com/dokterbob/macos-speech-server) (Parakeet TDT
0.6B v3, FluidAudio) on an M-series Mac Studio, at `http://127.0.0.1:8120/v1/audio/transcriptions`.
Warm latency was about 0.05 s for 5 s of audio and about 0.2 s for 60 s. The preview window is at most
12 s, so each pass is well inside the 1 s cadence.

**Not in scope.** A true streaming protocol (for example WebSocket or OpenAI Realtime) for custom
endpoints. This change works with any server that already implements the batch endpoint.
