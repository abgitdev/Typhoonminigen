#!/usr/bin/env python3
"""Compile production pure input code without app paths, Keychain, models or startup."""
from pathlib import Path
import os, subprocess, tempfile
root=Path(__file__).resolve().parents[1]
src=root/'Sources/Typhoonminigen'
vm=(src/'ViewModels/GenerateViewModel.swift').read_text()
# TriggerPlaceholder is the last declaration; use its actual production implementation.
trigger=vm[vm.index('enum TriggerPlaceholder'):]
canvas=vm[vm.index('func useResultAsReference()'):vm.index('func selectReferenceImages()')]
assert 'addReference(from: url, reservation: reservation)' in canvas
assert 'addReference(fromImageData: try ImageSaver.pngData(img)' in canvas
with tempfile.TemporaryDirectory(prefix='typhoon-audit-inputs-') as tmp:
    folder=Path(tmp)
    (folder/'Trigger.swift').write_text('import Foundation\n'+trigger)
    files=['Services/ReferenceSize.swift','Models/OrderedImportQueue.swift','Services/AppOperationGate.swift','Services/HFCredentialResolver.swift','Services/PNGMetadata.swift','Services/StoredPath.swift','Services/ImageSaver.swift','Services/FileDigest.swift','Services/ReferenceImageLoader.swift']
    files.append('Localization/L10n.swift')
    subprocess.run(['xcrun','swiftc','-module-cache-path',os.environ.get('TYPHOON_CHECK_MODULE_CACHE', str(folder/'module-cache')),'-swift-version','6','-parse-as-library',*[str(src/f) for f in files],str(folder/'Trigger.swift'),str(root/'Tests/AuditChecks/LocalizationFixture.swift'),str(root/'Tests/AuditChecks/InputChecks.swift'),'-o',str(folder/'checks')],check=True)
    subprocess.run([str(folder/'checks'),str(folder)],check=True,timeout=30)
