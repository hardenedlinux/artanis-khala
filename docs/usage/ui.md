# Khala UI

Build the React UI:

```sh
cd ui
npm ci
npm run build
```

Or run `tools/build-ui.sh`. Artanis serves the build at `/khala/`; the
ComfyUI-compatible node editor remains at `/`.

For development run `npm run dev` in `ui/`. Vite serves `/khala/` and proxies
Khala's API, WebSocket, image, upload, prompt and history routes to port 3130.

## Reproducing a reply

Each assistant reply in the chat page carries a provenance line under it,
`seed N · reproducible`, or `greedy · reproducible` when the temperature is 0.
The seed is the one the engine actually drew with — an unset seed is filled in
by the engine and reported back — so the line always names a seed you can put
in the Seed field to draw the same reply again.

**Keep this version** stores the request that produced the reply (model,
messages, options and seed) next to the text you saw, in the user's data
directory under `keeps/`. **Replay** runs that stored request again with its
stored seed and reports `identical` when the text comes back unchanged, or
`differs` when it does not; the guarantee names the model fingerprint the
comparison was made in (the model file's SHA-256 among others), so a model
that was replaced since the version was kept shows up as a fingerprint change
rather than a silent difference.
