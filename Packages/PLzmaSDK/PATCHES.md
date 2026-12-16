# Local patches

Vendored from PLzmaSDK 1.6.2 (commit 4dbac7ac03ffd7f69ea5b03ec149683a351c37a9).

1. `src/plzma_encoder_impl.{hpp,cpp}`: when a folder is added, the encoder now
   also stores the folder itself and every sub-folder as directory items
   (`kpidIsDir`, directory attribute, size 0). Upstream only stored files, so
   empty folders were lost.

The Package.swift drops upstream's test targets. Everything else is unchanged.
