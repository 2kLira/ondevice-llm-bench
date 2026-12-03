# Propuesta A: rigor antes que cifras bonitas

**Tesis.** A un reclutador técnico no lo convence un tok/s alto sino uno con intervalo de confianza y un comando para reproducirlo. Toda cifra del README sale de un JSON crudo generado por `bench`, con hash del modelo, versión de mlx-swift-lm (3.33.0, fijada por commit en Package.resolved), modelo de dispositivo, versión de SO y `thermalState` al inicio y al final de cada corrida.

## Qué medir y qué no

Cinco métricas, separadas. **Prefill** (tok/s de procesamiento del prompt) y **TTFT** en tres longitudes de prompt: 128, 512 y 2048 tokens. **Decode** (tok/s de generación) a salida fija de 256 tokens. **Memoria**: `Memory.peakMemory` de MLX y `phys_footprint` del proceso (vía `task_vm_info`), reportadas lado a lado, porque en iOS el jetsam mira la segunda. **Energía** en Mac como julios por token. **Temperatura** solo como `thermalState` y como degradación de tok/s en una prueba sostenida.

No medimos calidad (perplejidad, tareas): es otro proyecto. Tampoco batería por corrida con `UIDevice.batteryLevel`: su granularidad la vuelve ruido.

## Protocolo exacto

**Fijar la salida.** No uso `generate(...)` para decode, porque se detiene en EOS y la longitud varía por modelo. Itero `TokenIterator` directamente 256 veces, sin chequear EOS, con `temperature = 0` (greedy) y `seed` fijo en `GenerateParameters`. Así cada modelo genera exactamente 256 tokens y el número es comparable. Qwen3 va con thinking apagado (`additionalContext: ["enable_thinking": false]`).

**Prompts.** Tres prompts fijos de texto en `prompts/`, recortados al número exacto de tokens por modelo. Sin `ChatSession`: cada corrida crea un KV cache nuevo para que nunca haya `cachedPromptTokenCount > 0`.

**Cronometraje.** `ContinuousClock` alrededor de cada paso, forzando `eval` del token para no medir trabajo perezoso. TTFT = desde la llamada hasta el primer token materializado. Verificación cruzada con `promptTime`/`generateTime` de `GenerateCompletionInfo`; diferencia mayor al 3 % marca la corrida.

**Warmup y repeticiones.** Por modelo: carga, 3 corridas de warmup descartadas (absorben la compilación JIT de kernels Metal del issue #93), luego 10 corridas medidas por cada longitud de prompt. Reporto mediana y IQR, más IC 95 % por bootstrap (10 000 remuestreos). Si el coeficiente de variación pasa del 5 %, el script lo avisa en la tabla.

**Control térmico.** Antes de cada modelo, espera hasta `thermalState == .nominal` y 60 s extra de enfriamiento. Si durante una corrida sube a `.serious`, se descarta y se repite. Mac: a corriente, sin Low Power Mode, `caffeinate -i`. iPhone: modo avión, brillo mínimo, sin cargar, batería entre 50 y 90 %.

**Orden.** Las 24 combinaciones (4 modelos × 2 bits × 3 longitudes) se ejecutan en orden aleatorio con semilla registrada, para que la deriva térmica no favorezca a quien va primero. Entre modelos, `Memory.clearCache()` y reset de `Memory.peakMemory = 0`. En iPhone, un proceso nuevo por modelo para que `phys_footprint` no herede basura.

**Energía.** Mac: `sudo powermetrics --samplers cpu_power,gpu_power -i 100` en paralelo, alineado por timestamp, integrado sobre la ventana de decode menos la potencia en reposo de 10 s previos. iPhone: un único test sostenido de 10 minutos por variante, reportando Δ% de batería y caída de tok/s, más una traza de Instruments (Power Profiler) publicada como archivo.

## Qué mostrar

Una tabla maestra por dispositivo: modelo, bits, tamaño en disco, prefill tok/s, TTFT@512, decode tok/s, peak MLX, phys_footprint, J/token, cada celda con mediana ± IQR. Cuatro gráficas: decode tok/s 4 vs 8 bit con barras de IC; TTFT contra longitud de prompt (líneas, escala log); tok/s contra memoria pico (frontera de Pareto); y tok/s en el tiempo durante 10 minutos sostenidos con el cambio de `thermalState` marcado. Cada gráfica lleva el comando que la generó.

## Modelos

| Modelo | Por qué |
|---|---|
| Llama-3.2-1B-Instruct | Base pequeña, referencia común |
| gemma-3-1b-it | Otra arquitectura al mismo tamaño |
| Qwen3-1.7B | Punto medio |
| Llama-3.2-3B-Instruct | Techo realista para iPhone |

Cada uno en 4 y 8 bit de mlx-community, fijados por `revision`. Si Llama-3B en 8 bit no entra en la memoria del iPhone, se reporta como "OOM": también es un dato. Ocho variantes × 3 longitudes × 10 corridas = 240 mediciones por dispositivo, unas 2 horas en Mac con enfriamientos.
