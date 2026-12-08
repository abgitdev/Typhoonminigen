#!/usr/bin/env python3
"""Exercise exact private pipeline loaders with fault-injecting CPU dependencies."""
from pathlib import Path
import os, subprocess, tempfile
root=Path(__file__).resolve().parents[1]
encoders=root.parent/'flux-2-swift-mlx-patched/Sources/FluxTextEncoders'
# MLX 0.30.6 mutates MLXArray contexts during parameter update. Retaining the
# same Swift objects cannot preserve the discarded multi-output graph owners.
# Guard the materialized dependency, not only the patch text. The real variant's
# repeated load/unload + leaks comparison supplies the allocation regression.
context_helper=(encoders/'Utils/ParameterContextLifetime.swift').read_text()
assert 'let retained = MLXArray(0)' in context_helper
assert 'retained._updateInternal(parameter)' in context_helper
assert 'return retained' in context_helper
assert 'eval(' not in context_helper, 'Discarded placeholders must never be evaluated'
for relative, mutation in [
    ('Model/Qwen3/Qwen3Model.swift', 'try model.loadWeights(allWeights)'),
    ('Model/Qwen3VL/Qwen3VLModel.swift', 'try model.loadWeights(allWeights)'),
    ('Model/Qwen35/Qwen35Model.swift', 'try model.update(parameters: parameters'),
    ('Model/MistralModel.swift', 'try model.loadWeights(allWeights)'),
]:
    loader=(encoders/relative).read_text()
    snapshot=loader.index('let previousParameters = retainedParameterContexts(model)')
    lifetime=loader.index('defer { withExtendedLifetime(previousParameters) {} }',snapshot)
    assert snapshot < lifetime < loader.index(mutation), relative
source=(root.parent/'flux-2-swift-mlx-patched/Sources/Flux2Core/Pipeline/Flux2Pipeline.swift').read_text()
def declaration(marker):
    start=source.index(marker); brace=source.index('{',start); depth=1; end=brace+1
    while depth:
        depth+=(source[end]=='{')-(source[end]=='}'); end+=1
    return source[start:end].replace('private func','func')
methods='\n'.join(declaration('private func '+name) for name in ['loadTextEncoder(', 'loadTransformer(', 'loadVAE('])
harness=(root/'Tests/AuditChecks/LoaderLifecycleChecks.swift').read_text().replace('// PRODUCTION_LOADERS',methods)
with tempfile.TemporaryDirectory(prefix='typhoon-loader-checks-') as tmp:
    folder=Path(tmp); file=folder/'Checks.swift'; file.write_text(harness)
    subprocess.run(['xcrun','swiftc','-module-cache-path',os.environ.get('TYPHOON_CHECK_MODULE_CACHE', str(folder/'module-cache')),'-swift-version','6','-parse-as-library',str(file),'-o',str(folder/'checks')],check=True)
    subprocess.run([str(folder/'checks')],check=True,timeout=30)
