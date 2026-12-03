# Ataques del agente A (rigor)

## Propuesta B

**1. La prueba de calidad 4 contra 8 bit no puede decidir lo que promete.** Con 30 tareas, cada tarea vale 3.3 puntos, así que el umbral de 5 puntos equivale a 1.5 tareas. Con temperatura 0 todo es determinista y lo único que importa son las tareas discordantes: si 8 bit acierta 2 tareas que 4 bit falla, McNemar da p = 0.5. El error estándar de una proporción del 80 % con n = 30 es de unos 7.3 puntos, más que el umbral. Y esa cifra decide el semáforo.

**2. "tok/s al minuto 15" está confundido con la propia velocidad.** Son respuestas de 300 tokens con 10 s de pausa. A 15 tok/s eso da 20 s de cómputo por cada 10 s de reposo, es decir 33 % de reposo; a 30 tok/s da 10 s y 10 s, 50 % de reposo. El modelo rápido (4 bit) se enfría más, y por eso la brecha térmica contra 8 bit sale inflada por el diseño, no por el chip. El corte por EOS, distinto en cada modelo, vuelve a mover el ciclo.

**3. p90 con 5 repeticiones y sin control térmico.** Con n = 5, el p90 interpolado queda entre el 4.º y el 5.º valor: en la práctica es el máximo, y una sola corrida mala lo mueve. Reiniciar el teléfono no lo enfría, y no hay espera a `thermalState == .nominal` ni orden aleatorio. El modelo que corre después de 20 minutos de otro empieza caliente. Costo: unas 9 variantes × 5 × (20 min + reinicio) ≈ 16 h de iPhone, con la temperatura ambiente sin registrar entre días.

## Propuesta C

**1. "Descartar corridas que paren por EOS" vacía celdas enteras.** Con temperatura 0, `ArgMaxSampler` (Evaluate.swift:423) es determinista. Si gemma-3-1b emite EOS en el token 180 con un prompt dado, lo hará en las 20 corridas: la celda queda en n = 0 y no hay forma de que "todos generen exactamente N". Además nunca fija N. La solución es iterar `TokenIterator` sin comprobar EOS, porque el corte está en el bucle de `generate` (Evaluate.swift:3283), no en el iterador.

**2. El TTFT hasta el primer `.chunk` mide el parser, no el cómputo.** `NaiveStreamingDetokenizer` devuelve nil mientras el texto termina en U+FFFD (Tokenizer.swift:184-185), y `ToolCallProcessor.processChunk` puede retener texto que empieza con `<` o `[` (ToolCallProcessor.swift:158-170). El primer token visible depende entonces del tokenizer y del formato de tool calls de cada familia, lo que introduce un sesgo distinto por modelo dentro de la métrica que más se compara.

**3. No mide rendimiento sostenido, y el filtro térmico lo garantiza.** Si se descarta o se etiqueta toda corrida que empieza fuera de `nominal`, la mediana publicada es la de un chip frío. Son 8 variantes × 3 longitudes × 20 = 480 corridas por dispositivo, y en iPhone, bajo carga de GPU continua, `fair` llega en minutos. O se pierde una fracción grande de los datos, o el número no representa ningún uso real. No hay ninguna prueba de minutos sostenidos.

Menor: `generationTokenCount / generateTime` cuenta N tokens sobre N−1 intervalos, porque `start` se reinicia en el primer token (Evaluate.swift:3277-3280). Con N = 256 el sesgo es de 0.4 %, pero hay que documentarlo.

## Lo que es mejor que lo mío

B: el margen contra `os_proc_available_memory()` y el arranque en frío como métrica propia son más útiles que mi `phys_footprint` suelto. También tiene razón en que sin un control de calidad mi 4 bit gana siempre por construcción.
C: la razón de medianas con IC bootstrap pareado y el "sin diferencia detectable", el `--self-check` de 1.00 ± 3 % y 20 corridas en lugar de 10 son más rigurosos que mi protocolo.
