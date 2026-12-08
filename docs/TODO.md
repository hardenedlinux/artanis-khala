# Khala TODO

## Model residency: multi-model host coexistence

Status: deferred. The design is too complex for the current stage, and there is
not enough varied hardware available to test it safely.

Today Khala keeps at most one local SonicBoom model resident. A future mode may
keep multiple local models resident in host memory when host memory is
sufficient, while still releasing all GPU residency for a model when it is
unloaded.

The future design must cover:

- deciding whether a target model can coexist with the resident model from
  measured host-memory availability;
- distinguishing host-resident weights from GPU-resident state;
- completely releasing the unloaded model's GPU weights, KV cache, expert pool,
  runtime captures, and temporary buffers;
- re-uploading host-retained weights without reading the GGUF file again;
- evicting host-retained models when another model needs memory;
- observable per-model host and GPU memory accounting;
- falling back to the current one-resident-model policy on low-memory hosts.

Definitions for the future mode:

- `host-resident`: model weights remain in host memory and can be uploaded to
  the GPU without reloading the file.
- `gpu-resident`: the model has executable weights or inference state on the
  GPU.
- `unloaded`: neither host weights nor GPU state can be reused by inference.

Acceptance criteria for the future mode:

- A model switch does not leave any GPU allocation from the old model.
- Model switches can reuse host-resident weights when memory permits.
- Host-resident models are evicted predictably under memory pressure.
- Low-memory behavior is unchanged unless the feature is explicitly enabled.
