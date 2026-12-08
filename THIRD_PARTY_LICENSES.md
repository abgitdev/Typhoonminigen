# Licenses and third-party notices

Typhoonminigen uses the [MIT license](LICENSE). Its dependencies retain their own licenses.
The app includes the complete texts in its **Licenses and third-party notices** viewer:
[viewer](Sources/Typhoonminigen/Resources/ThirdPartyNotices/index.html),
[component manifest](Sources/Typhoonminigen/Resources/ThirdPartyNotices/manifest.json), and
[original license/NOTICE files](Sources/Typhoonminigen/Resources/ThirdPartyNotices/licenses).

The manifest records pinned package revisions, source locations, notice hashes and the compiled
modules belonging to each component. It includes the patched FLUX Swift engine, MLX Swift and
its embedded C/C++ components, Swift Transformers, Jinja, Hugging Face, EventSource, yyjson,
and the linked Swift Atomics, Collections, Crypto, NIO and Numerics modules. Original upstream
NOTICE files are retained without removing acknowledgements for other parts of their projects.

The resolved dependency graph also contains packages for engine command-line tools or other
platforms. A resolved package alone does not establish that it is shipped in the macOS app.
The verifier compares the inventory against the application's actual linker input list.

| Material | Distribution and terms |
|---|---|
| Application and linked dependencies | Software license and notice texts are included in the app. The engine's modifications are supplied in `patches/`. |
| Model weights | Downloaded or imported separately; no model weights are bundled. The selected model's terms apply. The application's MIT license does not grant model redistribution rights. |
| LoRA adapters and training data | Created or imported by the user. Source model, adapter and dataset terms remain separate from the application license. |
| Generated images | The software notices do not determine rights in inputs or outputs. Consult the applicable model and content terms. |
| Real-ESRGAN upscaler | Its pinned release archive is downloaded separately when requested; its executable, dependencies and model files are not bundled. Consult the [upstream project](https://github.com/xinntao/Real-ESRGAN) and release notices. |

## Optional SAM 2.1 Tiny model

The optional object selector uses [Apple’s Core ML Float16 conversion of SAM 2.1 Tiny](https://huggingface.co/apple/coreml-sam2.1-tiny), pinned to revision `39ae0a8a83e5e6cd196e804bf7cccc5f8171f306`, under **Apache-2.0**. SAM 2 / SAM 2.1 originate from FAIR / Meta; the Apple model card credits the Hugging Face Core ML conversion fork. Typhoonminigen does not bundle model weights or modify the downloaded payload.

The app’s separate **Optional model notices** section includes the original pinned [Apple model card](Sources/Typhoonminigen/Resources/ThirdPartyNotices/models/sam21-tiny-README.md), full [Apache-2.0 license](Sources/Typhoonminigen/Resources/ThirdPartyNotices/models/sam2-LICENSE.txt), and [attribution/source notice](Sources/Typhoonminigen/Resources/ThirdPartyNotices/models/sam21-tiny-NOTICE.txt). These terms are available offline for downloads and imports. New downloads include the pinned model card, and the installer copies the license and attribution alongside the owned model package. Existing imported model folders are not modified.

Run `python3 tools/check_third_party_notices.py` to check source resources and package pins.
After building, add `--derived-data .build-xcode --configuration Release` to verify the pinned
checkout notices and actual linked modules. Add `--bundle /path/to/Typhoonminigen.app` to verify
the exact notice payload of a distribution bundle without launching it. A changed dependency,
license, notice or linked component requires an explicit inventory update before packaging.
