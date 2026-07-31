

# Typhoonminigen

[![build](https://img.shields.io/github/actions/workflow/status/abgitdev/Typhoonminigen/build.yml?branch=main&label=build)](https://github.com/abgitdev/Typhoonminigen/actions/workflows/build.yml) ![Version 2.0](https://img.shields.io/badge/version-2.0-blue) ![Build 19](https://img.shields.io/badge/build-19-blue) [![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE) ![macOS 14+](https://img.shields.io/badge/macOS-14%2B-lightgrey?logo=apple&logoColor=white) ![Apple Silicon](https://img.shields.io/badge/Apple_Silicon-M1--M4-black?logo=apple&logoColor=white) ![Built with MLX + Swift](https://img.shields.io/badge/built_with-MLX_%2B_Swift-orange?logo=swift&logoColor=white) ![Swift 6.0+](https://img.shields.io/badge/Swift-6.0%2B-F05138?logo=swift&logoColor=white) [![last commit](https://img.shields.io/github/last-commit/abgitdev/Typhoonminigen?color=blue)](https://github.com/abgitdev/Typhoonminigen/commits/main) ![PRs welcome](https://img.shields.io/badge/PRs-welcome-brightgreen)

Un generador de imágenes nativo para macOS de **FLUX.2 Klein**, que se ejecuta completamente en el dispositivo local en Apple Silicon mediante **MLX**: sin Python, sin ComfyUI, sin servidor local. Escribe un prompt en **cualquier idioma**, presiona Generar y obtén una imagen. Imágenes de referencia (imagen-a-imagen), adaptadores LoRA y, desde la versión 2.0, un **Estudio de Entrenamiento LoRA completo en el dispositivo**, una **Biblioteca de 247 escenas** y una galería donde cada imagen conserva su receta reproducible.

> Sin afiliación con los LLM "Typhoon" de SCB 10X ni con ningún otro proyecto con el nombre Typhoon. "FLUX" es una marca registrada de Black Forest Labs; este es un cliente independiente para el mismo.

![Typhoonminigen — Generate view with live telemetry](docs/screenshots/generate.jpg)

*La pestaña Generate: nivel y calidad del modelo, un control deslizante real de pasos, presets de relación de aspecto, referencias, vista previa en vivo; con telemetría completa del sistema a la derecha, todo renderizado completamente en el dispositivo local.*

## Requisitos

- **Mac con chip Apple Silicon** (M1 o posterior). Los Mac con Intel no son compatibles (MLX es exclusivo de Apple Silicon).
- **macOS 14 (Sonoma) o posterior.**
- **RAM:** 16 GB es cómodo para **Klein 4B**; **Klein 9B** requiere **32 GB** (alcanza un pico de ~19–20 GB).
  La aplicación selecciona un nivel según tu RAM y advierte antes de cualquier riesgo de swapping.
  - **Entrenamiento LoRA:** Klein 4B entrena en un Mac de **32 GB** (pico ~22 GB a 512 px); el entrenamiento de Klein 9B necesita **48 GB+** — la aplicación es transparente al respecto y rechaza una ejecución que no cupiera.
  - **8 GB no es recomendable.** La aplicación funciona (solo Klein 4B, con resolución de salida auto-limitada a ~896 px), pero depende mucho del swap y es lenta (~2 min/imagen), y los procesos más exigentes en memoria —mejora de prompts con IA o combinar varias imágenes de referencia a la vez— pueden quedarse sin memoria. No dañará tu Mac, pero no esperes un flujo de trabajo cómodo.
- **Disco:** ~8 GB para Klein 4B (transformer + codificador), ~26 GB para Klein 9B.

## Modelos

La aplicación descarga los pesos del modelo automáticamente la primera vez que los necesites; nada está incluido en este repositorio. Aceptas la licencia de cada modelo bajo tu propia cuenta de Hugging Face.

| Nivel | Parámetros | Codificador de texto | Licencia | Descarga |
|---|---|---|---|---|
| **Klein 4B** (predeterminado) | 4B | Qwen3-4B | Apache-2.0 | Sin token — solo presiona Descargar |
| **Klein 9B** | 9B | Qwen3-8B | Licencia FLUX.2 Klein [No Comercial] | Restringida — necesita un token HF gratuito + aceptación de licencia |

Ambos niveles comparten un solo VAE. La guía (guidance) está fija en **1.0** (los niveles destilados de Klein son sin CFG); los pasos por defecto son 4, el punto óptimo destilado de Klein, y son ajustables en la aplicación. El codificador Qwen3 **entiende prompts en cualquier idioma nativamente** — no se necesita traducción.

Para el **Klein 9B** restringido, crea un token de **Lectura** gratuito en [huggingface.co/settings/tokens](https://huggingface.co/settings/tokens), acepta la licencia de Klein 9B (la aplicación te enlaza directamente a ella) y pega el token en la pestaña **Models** de la app. Klein 4B no necesita token.

## Instalación

### Opción A — descargar una aplicación precompilada (más fácil)

1. Descarga `Typhoonminigen.app` desde la página de [Releases](../../releases).
2. macOS cuarentena las aplicaciones descargadas de internet. Como esta compilación aún no está firmada con un certificado de Apple Developer de pago, debes eliminar esa bandera **una sola vez**. Esta es la forma estándar de ejecutar una aplicación open-source sin firmar — no un hack:

   **Más fácil — Terminal (una línea):**
   ```bash
   xattr -d com.apple.quarantine /path/to/Typhoonminigen.app
   ```
   (Arrastra la app a la ventana de Terminal para pegar su ruta.)

   **O — sin Terminal:** haz doble clic en la app, deja que macOS la rechace, luego abre **Ajustes del Sistema → Privacidad y Seguridad**, desplázate hacia abajo y haz clic en **“Abrir de todos modos”** junto al mensaje de Typhoonminigen. Confirma una vez.

3. Abre la aplicación, ve a la pestaña **Models** y descarga un nivel.

> ¿Prefieres compilarlo tú mismo? No necesitas nada de lo anterior — las apps compiladas localmente no son cuarentenadas.

### Opción B — compilar desde el código fuente

Requiere **Xcode 26** con la **Metal Toolchain** (`xcodebuild -downloadComponent MetalToolchain`, una sola vez, ~688 MB).

> **Compila con `xcodebuild`, no con `swift build`.** SwiftPM plano no puede compilar los shaders Metal de MLX, y la aplicación se cerraría con error en tiempo de ejecución con `Failed to load the default metallib`.

El motor es temporalmente un **fork local**: upstream 
[`flux-2-swift-mlx`](https://github.com/VincentGourbin/flux-2-swift-mlx) `v2.4.0` más parches incluidos ([`patches/`](patches)) — una corrección de caché RoPE (renderizados corruptos cuya tamaño transpone al anterior, p. ej. retrato justo después de paisaje) y una corrección de subtítulos DOP para entrenamiento LoRA.
`Package.swift` lo espera como un checkout vecino llamado `flux-2-swift-mlx-patched`; una vez que upstream publique las correcciones, volverá el pin de URL plana y este paso desaparecerá.

```bash
git clone https://github.com/abgitdev/Typhoonminigen.git

# Fork del motor: clona upstream v2.4.0 AL LADO del checkout de la app, aplica los parches incluidos (en orden)
git clone --branch v2.4.0 --depth 1 https://github.com/VincentGourbin/flux-2-swift-mlx.git flux-2-swift-mlx-patched
for p in Typhoonminigen/patches/*.patch; do git -C flux-2-swift-mlx-patched apply "../$p"; done

cd Typhoonminigen
tools/bundle_app.sh Release          # compila y ensambla ~/Desktop/Typhoonminigen.app
```

La primera compilación compila MLX (incluidos los shaders Metal) desde el código fuente — esa parte es lenta.
La dependencia `mlx-swift` está fijada en `0.30.6` (0.31.4 rompe el código de entrenamiento del motor).

## Qué hace

- **Texto-a-imagen** en cualquier idioma.
- **Imagen-a-imagen** — hasta 4 imágenes de referencia, opcionalmente descritas por ti por un pequeño modelo de visión en el dispositivo (Qwen3.5-VLM 4B — una descarga separada de ~3 GB la primera vez que usas Describe, sin token).
- **Estudio de Entrenamiento LoRA** — entrena tu propio LoRA completamente en este Mac: fotos de entrada, subtítulos automáticos, curva de pérdida en vivo, comparación de checkpoints, publica en tu biblioteca. Sin nube, sin Python.
- **Adaptadores LoRA** — importa `.safetensors` (o directamente desde una URL de Hugging Face), verificación automática de compatibilidad por nivel, palabras activadoras por adaptador, cualquier cantidad fusionada a la vez.
- **Biblioteca de Escenas** — 247 escenas listas, ajustadas a mano en 19 estudios, cada una vista previa por un render real de esa receta exacta — y totalmente editables: oculta lo que quieras, añade tus propias tarjetas.
- **Presets de prompts** — fragmentos de frases curados y ordenados por BFL (cámara, iluminación, estilo…) más los tuyos propios.
- **Cola y lotes** — renderiza una serie; te notificamos cuando termine una ejecución larga.
- **Galería** — cada imagen conserva su receta completa **dentro del PNG**; arrastra una de vuelta al lienzo (o usa “Remix”) para restaurar los ajustes exactos, o arrastra cualquier imagen directamente al Finder.
- **Upscale** ×2/×4 vía Real-ESRGAN.
- **Telemetría del sistema en vivo** — CPU / GPU / RAM / memoria MLX / disco.
- **Gestión de modelos** — descarga, importa pesos MLX existentes, elimina, descarga para recuperar RAM.

**Qué no hace** — Klein es un modelo destilado de 4 pasos en un motor fijado: sin prompts negativos, sin elección de sampler/CFG, y sin inpainting, outpainting, máscaras o ControlNet. La imagen-a-imagen regenera toda la escena desde tus referencias en lugar de editar parte de una.

## Novedades en 2.0 — 57 nuevas funciones

La versión 2.0 es el lanzamiento más grande hasta la fecha: **57 nuevas funciones** en siete áreas, más una corrección de renderizado a nivel de motor y **150+ correcciones menores** de dos auditorías completas de la base de código.

### 🎓 Estudio de Entrenamiento LoRA — entrena en tu Mac (16)

![LoRA Training Studio](docs/screenshots/training.jpg)

- **Talleres** — reúne 10–50 fotos de un concepto, elige una palabra activadora, edita subtítulos por imagen; los subtítulos `.txt` laterales se importan automáticamente.
- **Subtitulado automático** con el modelo de visión local — recorre la cola de entrenamiento, cada subtítulo se guarda en el momento en que se escribe.
- **Instrucción de subtitulado editable** por taller, con presets por tipo de concepto (persona, mascota, objeto, estilo).
- **Herramientas de subtitulado masivo** — buscar y reemplazar con vista previa en vivo “afecta N de M”, añadir al inicio/final.
- **Verificación de palabra activadora en subtítulo** con corrección en un clic (el motor añade la activadora en tiempo de entrenamiento).
- **Forgia de entrenamiento** — nivel, pasos, resolución, rango, frecuencia de checkpoints, regularización; puertas de preparación en vivo (¿pesos en disco? ¿cabe la RAM?); el conjunto de datos queda inmutablemente congelado por ejecución.
- **Insight del conjunto de datos** — una línea en vivo “cada una de tus N imágenes se ve ~X×” con bandas de asesoramiento fuente mientras eliges el conteo de pasos.
- **Monitor de entrenamiento en vivo** — curva de pérdida (raw + suavizada), marcadores de checkpoint, Pausar, Checkpoint a mitad de ejecución, y una parada elegante que guarda un checkpoint primero.
- **Cola de entrenamiento** — encola varios entrenamientos; se ejecutan uno tras otro, y los renderizados encolados durante un entrenamiento se disparan en el momento en que el entrenador queda inactivo.
- **Matriz de comparación de checkpoints** — prompts de validación × checkpoints, con la línea base sin LoRA del motor fijada arriba; un lightbox recorre un prompt a través del tiempo de entrenamiento con la misma semilla.
- **Publica** el mejor checkpoint directamente en tu biblioteca de LoRA — palabra activadora configurada, con una tarjeta de modelo exportable generada automáticamente.
- **Extiende un entrenamiento terminado** (+250/+500/+1000 pasos) desde su último checkpoint con el momento del optimizador intacto — la corrección para “se ve poco entrenado”.
- **Clona cualquier entrenamiento** como borrador para hacer A/B de un solo ajuste.
- **Conjuntos de prompts de validación reutilizables**, con una semilla fija opcional por prompt.
- **Retención rodante de checkpoints** (conserva los últimos N conjuntos de pesos — las vistas previas siempre se quedan) y **augmentación espejo** para duplicar un conjunto de datos pequeño en el momento de la forja.
- **Puertas de memoria honestas** — Klein 4B entrena en un Mac de 32 GB; una ejecución de 9B que no cupiera se rechaza de entrada en lugar de congelar tu Mac.

### 🧬 Biblioteca LoRA (10)

- **Apilamiento ilimitado** (antes 2) — añade cualquier cantidad de adaptadores compatibles, cada uno con su propia intensidad.
- **Barrido de intensidad** — un clic encola el mismo prompt + semilla de 0.6 → 1.1 para encontrar el punto óptimo.
- **Fija una intensidad predeterminada** por adaptador — preseleccionada en cada futura adición.
- **Hornea una intensidad en una copia** — para que 1.0 del nuevo archivo signifique exactamente tu 0.8.
- **Fusiona** varios adaptadores del mismo nivel en un solo `.safetensors`.
- **Tarjetas de identidad** — descripción, intensidad predeterminada, procedencia y fecha para cada adaptador.
- **Importa desde una URL de Hugging Face** — la compatibilidad se verifica contra el encabezado del archivo *antes* de que empiece la descarga grande.
- **Ciclo completo de metadatos** — las etiquetas de activación y modelo base se leen desde metadatos ai-toolkit/kohya al importar y se vuelven a escribir al publicar, para que los adaptadores sigan siendo portátiles.
- **Botones copiar-activación y revelar-en-Finder** en cada fila de adaptador.
- **Marcador de posición `[trigger]`** — coloca la palabra activadora del LoRA activo exactamente donde la quieras en un prompt.

### ✨ Generate (10)

- **Control deslizante real de pasos** (1–50) — el punto óptimo destilado de 4 de Klein sigue siendo el predeterminado; súbelo para buscar detalles, sin recargar el modelo.
- **Presets de calidad** — elige la cuantización por nivel: Klein 4B Bajo/Medio/Mejor/Óptimo, Klein 9B Estándar/Óptimo (con una nota honesta cuando dos niveles renderizan idénticamente).
- **Siete presets de relación de aspecto**, todos en el punto óptimo de ~1 MP de Klein.
- **Hasta 4 imágenes de referencia** (antes 3).
- **Revelar mejora-de-prompt** — el prompt reescrito exacto que vio el modelo se guarda con la imagen y se muestra en la galería. Sin más caja negra.
- **Insights IA: Preguntar** — pregúntale al modelo de visión local lo que quieras sobre tu renderizado.
- **Insights IA: Comparar** — puntúa qué tan cerca coincide el resultado con tu referencia (escena + estilo, 0–10).
- **Intercambio referencia ⇄ resultado** — haz clic en la miniatura de referencia en un renderizado para alternar entre ellos en su lugar; la verificación de identidad honesta.
- **Guardar como tarjeta** — captura todo el formulario (prompt, chips, modelo, pasos, calidad, tamaño, semilla) más el renderizado en pantalla en tu propia tarjeta de Biblioteca.
- **Telemetría de renderizado en vivo** — el lienzo dice qué está pasando antes del paso 1, muestra s/paso durante el renderizado, y cada imagen registra su velocidad y RAM pico real.

### 📚 Biblioteca (5)

![Library — 247 scenes across 19 studios](docs/screenshots/library.jpg)

- **Reconstruida desde cero: 247 escenas listas en 19 estudios** — cine, retrato, producto, interiores, exteriores, comida, automoción, anime, arte conceptual de juegos y más.
- **La vista previa de cada tarjeta es un renderizado real de esa receta exacta** — no una ilustración.
- **Las tarjetas restauran sus ajustes fijados** (modelo, pasos, calidad, tamaño — muchas fijan la semilla exacta, para que renderizar sin cambios reproduzca la vista previa).
- **Totalmente editable** — oculta cualquier tarjeta incorporada o estudio completo, Eliminar todo, Restaurar todo; nada se destruye nunca.
- **Tus propias tarjetas y secciones** — construye tarjetas en un editor con portada, chips y ajustes fijados, o guarda una directamente desde Generate.

### 📦 Modelos y descargas (6)

- **Pestaña Models reconstruida** — agrupada por nivel, una fila por componente, incluidos los pesos base (no destilados) sobre los que corre el entrenamiento LoRA.
- **Descargas reanudables** — las descargas interrumpidas, canceladas o incluso con fallo continúan desde donde se detuvieron.
- **Descargas paralelas** — los archivos grandes se transmiten como seis fragmentos de rango simultáneos; cada segmento se reanuda desde su desplazamiento exacto.
- **Cola de descargas** — encola varias descargas; se ejecutan una tras otra.
- **La pestaña Models sigue siendo usable durante una descarga** — encola más, elimina otros modelos.
- **El modelo de visión es visible y pre-descargable** — variantes de 4-bit (recomendado) y 8-bit, con un interruptor “activo” explícito.

### 🖼 Galería y Cola (7)

- **Búsqueda y filtros** — busca por prompt, nombre LoRA o semilla exacta; filtra por modelo, adaptador o calidad, con un conteo en vivo.
- **Conteos de renderizado por LoRA** — cada adaptador muestra cuántos renderizados lo usaron; haz clic para ir a la galería pre-filtrada.
- **Upscale por lotes** — la selección múltiple ×2/×4 recorre la cola con aislamiento de errores por tarea.
- **Etiquetas “Iteración N / M”** cuando un prompt tiene varias variantes de semilla.
- **Cola: mover-al-principio**, más un “paso X / N” en vivo y ETA en la tarea en ejecución.
- **Barra lateral agrupada** con un punto de actividad en vivo en Cola mientras corre una ejecución.
- **Flechas grandes ‹ ›** en la vista de detalle de la galería.

### 🛡 Sistema y seguridad (3)

- **Chip de salud** — una advertencia en la barra de estado en rojo cuando el swap o el disco libre alcanzan niveles riesgosos, con consejos de recuperación; desaparece cuando ambos se recuperan.
- **Reparar Biblioteca** — sincroniza la galería con la carpeta Images: los PNGs con receta se readoptan con metadatos completos, los registros muertos se recortan, los sueltos ilegibles se cuarentenan — los archivos nunca se eliminan.
- **“Eliminar todos los datos” se volvió más estricto** — ahora también borra ajustes, el token del Keychain y las entradas de esta app en la caché compartida de HuggingFace, y reporta cualquier cosa que no pueda eliminar.

### 🔧 Bajo el capó

- **Corrección del motor (parche incluido):** los renderizados ya no se colapsan en bandas repetidas cuando un tamaño transpone al anterior (retrato justo después de paisaje) — una colisión de caché RoPE corregida en la fuente.
- **150+ correcciones y cambios de endurecimiento** de dos auditorías adversariales completas — higiene de autenticación de descarga, carreras de traspaso de cola, casos límite de estado de entrenamiento, escrituras atómicas, exposición honesta de errores.

## Capturas de pantalla

**Models — dos niveles de calidad (Klein 4B / 9B) más los pesos base sobre los que corre el entrenamiento LoRA, cada componente descargable por separado.**

![Models](docs/screenshots/models.jpg)

**Componentes compartidos — el VAE y el modelo de visión Describe/Auto-caption (4-bit o 8-bit), con un interruptor activo explícito.**

![Shared components](docs/screenshots/models-shared.jpg)

**Galería — cada renderizado guardado con su receta completa; busca por prompt, LoRA o semilla, filtra por modelo o calidad.**

![Gallery](docs/screenshots/gallery.jpg)

**Cada imagen conserva su receta completa dentro del PNG.** Abre cualquier resultado para copiar el prompt, escalarlo o “Remix” los ajustes exactos — semilla, tamaño, pasos, LoRA y todo.

![Recipe & Remix](docs/screenshots/recipe.jpg)

**Sistema — CPU / GPU / RAM / MLX / disco en vivo, mantenimiento con un clic y un “Eliminar todos los datos” genuinamente completo.**

![System](docs/screenshots/system.jpg)

## Privacidad

Todo se ejecuta localmente. La aplicación no conserva analíticas ni escribe nada en el log unificado de macOS. Tus renderizados a resolución completa (cada uno con su receta incrustada) viven en `~/Library/Application Support/Typhoonminigen/Images/`; los logs, el índice de la galería y las miniaturas están junto a ellos (y bajo `~/Library/Caches/…`, `~/Library/Logs/…`) y son borrables desde la pestaña System. Tu token de Hugging Face se almacena en el **Keychain** de macOS; se envía solo a huggingface.co para autenticar descargas restringidas.

## Desinstalación

Los modelos son varios GB y viven en tu `~/Library`, y algunos pesos están en caché en `~/.cache/huggingface` compartida — **arrastrar la app a la Papelera no los elimina** (macOS no puede limpiar tras una app eliminada). Para recuperar el espacio, abre **System → “Eliminar todos los datos”** *antes* de borrar la app: un clic borra los modelos y codificadores, las entradas de esta app en la caché compartida de HuggingFace (las cachés de otras herramientas quedan intactas), tu galería, LoRAs, datos de entrenamiento, presets, cachés y logs — y reporta cualquier cosa que no pueda eliminar. Luego arrastra la app a la Papelera.

## Licencia

Código de la app: **[MIT](LICENSE)**. Componentes de terceros y licencias de modelos: **[THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)**. Klein 4B es Apache-2.0 (uso comercial OK); **Klein 9B es no comercial** bajo la licencia FLUX.2 Klein — su uso queda entre tú y Black Forest Labs.

## Soporte

Si esto te es útil, puedes invitarme a un café — totalmente opcional, la app es gratuita.

☕ **[ko-fi.com/abgitdev](https://ko-fi.com/abgitdev)**

## Créditos

Construido sobre [`flux-2-swift-mlx`](https://github.com/VincentGourbin/flux-2-swift-mlx) (el motor MLX de FLUX.2) y [`mlx-swift`](https://github.com/ml-explore/mlx-swift). Modelos de [Black Forest Labs](https://blackforestlabs.ai) (FLUX.2 Klein) y el equipo Qwen (codificadores de texto); upscale por [Real-ESRGAN](https://github.com/xinntao/Real-ESRGAN).
