# Decisiones de diseño

*In English, in short: three reviewers with opposite priorities designed this benchmark independently and attacked each other's designs; this log records every disagreement, who was right and why, and every correction made after an external review of each milestone. The protocol itself is described in English in [METHODOLOGY.md](METHODOLOGY.md).*

Este benchmark se diseñó enfrentando a tres revisores con prioridades opuestas. A es un ingeniero de rendimiento obsesionado con el rigor. B es un ingeniero de producto iOS al que solo le importa lo que nota un usuario. C es un escéptico estadístico que asume que todo benchmark publicado miente. Cada uno escribió una propuesta sin ver las otras, después atacó las otras dos con argumentos verificables, y al final yo arbitré. Las propuestas y los ataques originales están sin editar en [`docs/proceso/`](proceso/).

Cada sección dice qué se discutió, quién tenía razón, por qué, y qué se tiró. Las referencias a código apuntan al tag 3.33.0 de `mlx-swift-lm` (`Libraries/MLXLMCommon/Evaluate.swift` salvo que se diga otro archivo), que es la versión que el repo fija.

## 1. Cómo forzar que todos los modelos generen la misma cantidad de tokens

C proponía temperatura 0 y descartar las corridas que terminaran antes por EOS. A y B lo rompieron con el mismo argumento: con temperatura 0 la librería usa `ArgMaxSampler` (línea 387), la salida es determinista, y si un modelo emite EOS en el token 180 lo hará en las 20 corridas. La celda queda vacía para siempre.

**Gana A.** El decode se mide iterando `TokenIterator` directamente con `maxTokens = 256`, sin revisar EOS. El corte por EOS vive en el bucle de `generate` (líneas 2011 y 3113), no en el iterador, así que esto no requiere tocar la librería. Lo que el modelo genera después de su EOS es texto sin sentido, pero el costo de cómputo por token no depende del contenido, y eso es lo que se mide. Queda documentado en la metodología.

Se descartó: descartar corridas por EOS (C) y dejar que cada modelo pare donde quiera (B), que hace que se compare trabajo distinto.

## 2. Cómo cronometrar sin cambiar lo que se mide

C atacó a A por "forzar `eval` del token" en cada paso: `TokenIterator.next()` deja el paso siguiente encolado con `asyncEval` (línea 1301) y devuelve el token anterior, así que un `eval` extra serializa CPU y GPU y baja el número.

**Gana C, con un matiz que A no vio y C tampoco dijo.** No hace falta ningún `eval` extra: `next()` ya devuelve `previousY.tokens.item(Int.self)`, que bloquea hasta que ese token existe. El harness solo lee el reloj cuando `next()` regresa. Eso respeta el pipelining y mide lo mismo que vería una app. El reloj es monotónico (`ContinuousClock`), anclado una sola vez por proceso a la hora unix para poder alinear las corridas con las muestras de energía; así un ajuste de NTP a mitad de corrida no altera ningún intervalo.

C también tenía razón en que la verificación cruzada del 3 % que proponía A no se puede hacer, porque `GenerateCompletionInfo` solo lo produce `generate`. La reemplazo por algo que sí funciona: por cada variante, una corrida extra con el `generate` público de la librería, cuyo decode tok/s se guarda en el CSV junto al del harness. Si difieren más de 5 %, el reporte lo marca. Eso responde a la pregunta de fondo de C, si el número del harness es el que obtendría una app real.

*Corrección tras la revisión del hito 2.* Las dos cifras no miden exactamente lo mismo, y el reporte lo corrige en vez de esconderlo: `GenerateCompletionInfo` divide N tokens entre un tiempo que solo cubre N − 1 intervalos, así que su tasa se multiplica por (N − 1)/N antes de comparar; `generate` se detiene en EOS, así que si la respuesta termina antes de 64 tokens la comparación se marca como no concluyente; y su `promptTime` no incluye el prefill, que ocurre dentro de `TokenIterator.init` antes de que arranque su cronómetro, así que la tasa de prefill de la librería se guarda pero no se compara con nada.

## 3. Qué es exactamente el tiempo al primer token

C quería medirlo hasta el primer `.chunk` de texto. A demostró que eso mide el detokenizer: `NaiveStreamingDetokenizer` retiene texto que termina en U+FFFD (`Tokenizer.swift` línea 184) y el `ToolCallProcessor` puede retener texto que empieza con `<` o `[`, y las dos cosas cambian por familia de modelo. B quería el primer token visible.

**Gana A.** TTFT es el tiempo de reloj de pared desde el string del prompt hasta que el primer token ID existe, e incluye la plantilla de chat y la tokenización, que era lo valioso de la propuesta de C. Prefill (tokens del prompt entre tiempo de prefill) se reporta aparte. El retraso de detokenización es de a lo más uno o dos tokens y no justifica un sesgo distinto por modelo en la métrica más comparada.

## 4. Conversación real con `ChatSession` o contexto nuevo en cada corrida

B quería una conversación de seis turnos con `ChatSession`, porque reutilizar KV cache es el uso real. C mostró que con respuestas de largo distinto, para el turno 4 cada modelo tiene un historial distinto, y un 8 bit que responde más corto parecería más rápido sin que el kernel tenga nada que ver.

**Gana C.** Nada de `ChatSession` en las mediciones. Pero la preocupación de B por prompts realistas se conserva: los tres largos de prompt (128, 512 y 2048 tokens) no son texto de relleno sino recortes de una misma conversación escrita de antemano, con turnos de usuario y de asistente fijos, pasada por la plantilla de chat de cada modelo. Así el prompt de 2048 representa "turno 6 de una conversación" y todos los modelos procesan exactamente el mismo historial.

## 5. Chip frío contra uso sostenido

A esperaba a `thermalState == .nominal` y descartaba corridas que llegaran a `serious`. C descartaba toda corrida que empezara fuera de `nominal`. B atacó a los dos: la tabla solo tendría números de chip frío, y un iPhone baja frecuencias en minutos. A atacó a B: su "tok/s al minuto 15" con pausas fijas de 10 s está confundido con la propia velocidad, porque un modelo a 30 tok/s descansa 50 % del tiempo y uno a 15 tok/s descansa 33 %.

**Los tres tenían parte de razón, así que hay dos regímenes con nombre propio.**

El régimen **ráfaga** es la comparación controlada: cada bloque de variante empieza en `nominal`, el orden es aleatorio, y responde "qué tan rápido es este modelo". Las corridas que suben de estado térmico no se borran: se guardan con su estado y el reporte dice qué fracción de cada celda terminó fuera de `nominal`. Borrarlas en silencio (A y C) es exactamente el tipo de cosa que esconde un benchmark.

El régimen **sostenido** responde "qué pasa a los 10 minutos". Usa ciclo de trabajo fijo por tiempo, no por tokens: 20 s generando, 10 s quieto, para todos los modelos. Eso elimina la confusión que señaló A y conserva el "alguien está leyendo" de B. Se reporta tok/s por ventana de 30 s con las bandas de `thermalState`, y la razón entre el último y el primer minuto. Tres repeticiones por variante en orden aleatorio.

*Corrección tras la revisión del hito 3.* Si un bloque o una sesión no lograba enfriarse a `nominal` dentro del tiempo límite, el error se tragaba y no quedaba ninguna fila: era justo el borrado silencioso que esta sección prohíbe, y sesgaba los datos hacia el chip frío. Ahora queda registrado como "no corrido" con el motivo, y el reporte lo cuenta. Igual con los procesos que mueren: se registran como `killed` (no como "sin memoria", porque desde dentro no se puede saber la causa) y la variante se salta en esa sesión en vez de reintentarse sin fin.

Se descartó el minuto 15 de B (con 8 variantes y 3 repeticiones son 6 horas de iPhone, y 10 minutos ya muestran el estrangulamiento en un teléfono) y la prueba de una sola corrida de A.

## 6. Cuántas corridas y qué estadística

A proponía 10 corridas, B 5, C 20. C mostró que con n = 10 el bootstrap percentil cubre de verdad cerca del 88 al 90 % en vez del 95 %, y A y C coincidieron en que el p90 de B con n = 5 es prácticamente el máximo.

**Gana C en el número de corridas, pero los tres se equivocaban en la unidad.** 20 corridas medidas por celda, después de 3 de calentamiento (A pedía 3 y C 2; con 3 el costo es mínimo y cubre la compilación JIT del issue #93 de mlx-swift-examples). Nunca media ± desviación estándar.

*Corrección tras la revisión del hito 1.* Las tres propuestas, y la primera versión de este documento, trataban cada corrida como una observación independiente y calculaban el intervalo con bootstrap sobre corridas. El revisor externo lo rompió con una simulación: con una razón real de 1.0 y ruido entre bloques (cada carga del modelo es un poco distinta), el "IC del 95 %" cubría la verdad solo el 50 % de las veces. Las corridas de un mismo bloque comparten carga, estado térmico y lo que estuviera haciendo el sistema, así que no son independientes. La unidad experimental es el bloque.

Lo que se publica ahora: por variante, la media geométrica de las medianas de bloque, con un intervalo t de Student en escala logarítmica sobre bloques. Para 4 contra 8 bit, cada par de bloques consecutivos (uno de cada cuantización, en orden alternado) da una razón de medianas, y el resultado es la media geométrica de esas razones con un intervalo t sobre pares. Si el intervalo cruza 1.0 la tabla dice "sin diferencia detectable". Para que eso tenga potencia hay 4 pares por modelo (8 bloques de 5 corridas por largo de prompt), en lugar de los 2 del diseño original. El test `test_review_paired_ratio_coverage_with_block_noise` repite la simulación del revisor y exige una cobertura entre 93 y 97 %. Sin remuestreo, el reporte es idéntico byte a byte si se regenera desde el mismo CSV.

Las corridas siguen dando p10 y p90 como dispersión, nunca como intervalo. Outliers: se marcan cuando |x − mediana| > 5 × 1.4826 × MAD (la MAD escalada para que estime la desviación típica); si la MAD vale 0, se usa 1.2533 por la desviación absoluta media. Se quedan en el CSV.

B tenía razón en algo que C no resolvía: un IC de ±1.5 % prueba que algo es significativo, no que se note. Por eso las gráficas de decode llevan una banda sombreada con la velocidad de lectura humana, y el reporte dice cuándo dos variantes están las dos por encima de ella. Los umbrales de B (0.5 s instantáneo, 3 s parece trabado, 8 tok/s velocidad de lectura) se citan como referencia de producto, no como verdad medida por este repo.

La crítica de B de que 480 corridas no caben en un iPhone no se sostiene: con decode de 256 tokens cada corrida dura segundos y el enfriamiento se hace por bloque, no por corrida. El script imprime el tiempo estimado antes de empezar.

## 7. Calidad: el desacuerdo más importante

A dejaba la calidad fuera por ser otro proyecto. C no la tenía. B la consideraba la métrica central: sin ella, 4 bit gana siempre por ancho de banda, aunque rompa el JSON que la app necesita. En la fase de ataque, A y C aceptaron que B tenía razón en el fondo y lo dijeron por escrito. Pero los dos destruyeron su diseño: con 30 tareas cada una vale 3.3 puntos, el umbral de 5 puntos equivale a 1.5 tareas, el error estándar de la diferencia ronda los 10 puntos, y McNemar con 2 tareas discordantes da p = 0.5.

**Gana B en el qué, A y C en el cómo.** Hay una evaluación de calidad, separada del benchmark de rendimiento, con 300 tareas verificables por script generadas con semilla fija (formato JSON con campos exigidos, aritmética, extracción, seguir instrucciones de formato), en inglés y español. Se reporta exactitud por variante con IC de Wilson y la diferencia 4 contra 8 bit con prueba de McNemar sobre las tareas discordantes. No hay umbral de "se queda 4 bit": hay una diferencia con su intervalo.

Corre solo en el Mac. Con greedy y los mismos pesos, el texto generado depende del modelo y no del dispositivo, así que repetirla en el iPhone gastaría horas de batería para obtener lo mismo. Esto es una suposición, y es verificable: el harness guarda un hash de los primeros 64 tokens generados de cada corrida en ambos dispositivos, y el reporte dice si coinciden.

## 8. Memoria

Aquí no hubo pelea real. `Memory.peakMemory` se resetea antes de cada corrida (C tenía razón en que resetearlo solo entre modelos mezcla las tres longitudes, como le señaló a A). Se guarda además `phys_footprint` del proceso vía `task_vm_info`, que es lo que mira el jetsam de iOS, y en iPhone `os_proc_available_memory()` al inicio para calcular el margen, que fue la mejor idea de B según los otros dos.

*Corrección tras la revisión del hito 2.* La primera versión muestreaba `phys_footprint` solo entre tokens. El revisor mostró que eso no ve el pico del prefill: el iterador limpia la caché de buffers de MLX justo después del prefill, antes de que el harness recupere el control, y ese pico transitorio es justo el que dispara jetsam con prompts largos. Ahora un hilo aparte muestrea la huella cada 5 ms durante toda la corrida.

## 9. Energía y batería

En el Mac, julios por token generado desde `powermetrics` a 100 ms, integrados solo sobre la ventana de decode, menos la potencia en reposo de los 10 s previos. C señaló que 100 ms no resuelven un prefill de 128 tokens, así que **no se publica energía de prefill**, solo de decode, que dura varios segundos.

En el iPhone no hay API pública de energía por proceso. Se registra `UIDevice.batteryLevel` al inicio y al final de cada sesión sostenida y se publica como "puntos de batería por sesión de 10 minutos", rotulado como estimación gruesa y nunca en la misma gráfica que los julios del Mac. B le reprochó a A publicar un Δ% de una sola corrida; con 3 repeticiones sigue siendo grueso, y el reporte lo dice. Temperatura en grados no se mide en ningún dispositivo: iOS no la expone y `thermalState` es lo que decide si el sistema estrangula.

## 10. Modelos

A y C querían Llama-3.2-1B, gemma-3-1b-it, Qwen3-1.7B y Llama-3.2-3B. B quería gemma-3-1b-it (más la variante QAT), Qwen3-1.7B, Llama-3.2-3B y Qwen3-4B.

**Elegí gemma-3-1b-it, Qwen3-1.7B, Llama-3.2-3B y Qwen3-4B, cada uno en 4 y 8 bit de mlx-community, con `revision` fijada.** La petición original era de 1B a 4B, y sin Qwen3-4B el benchmark se detiene en 3B. C quería sacarlo porque probablemente no quepa en un iPhone en 8 bit; A y B respondieron que un OOM medido es justamente el dato del techo, y tienen razón: el harness registra el fallo de carga como resultado, con su `phys_footprint` y su margen. Además Qwen3-1.7B contra Qwen3-4B da una comparación de tamaño dentro de la misma familia.

Llama-3.2-1B quedó como modelo opcional en la configuración (un comando lo agrega) porque con gemma ya hay un 1B y el presupuesto de tiempo del iPhone es lo que limita. La variante QAT de gemma se descartó: C mostró que mezcla método de entrenamiento con cuantización, y B lo aceptó. Qwen3 corre con `enable_thinking: false`.

## 11. Candados de reproducibilidad

Del lado de C: un `--self-check` que corre la misma variante dos veces y exige que la razón de medianas quede en 1.00 ± 3 %; si no, el script se niega a publicar. Del lado de A: cada fila del CSV lleva el commit del repo (marcado `-dirty` si había cambios sin commit), versiones de mlx-swift y mlx-swift-lm (de `Package.resolved`), revisión de Hugging Face, modelo de dispositivo, versión de SO, estado de energía y la semilla del orden aleatorio. Ninguna cifra del README se escribe a mano: un script las saca del CSV y reescribe el bloque marcado del README.

El campo `origin` de cada registro protege contra accidentes (que un dato de prueba se cuele a los resultados), no contra falsificación: cualquiera puede escribir "harness" en un archivo. La defensa contra números inventados es que cada fila dice de qué commit, configuración y dispositivo salió, y que cualquiera puede volver a correrlo. La ingesta además rechaza archivos duplicados, capturas de energía que se solapan y cualquier número derivado que no se pueda recalcular desde los timestamps crudos.

## 12. Quién elige el titular

Ningún agente propuso esto, pero el encargo exigía arriba del README "el hallazgo más sorprendente en una frase", y elegirlo a mano después de ver los datos es exactamente el sesgo que C buscaba. La frase la elige una regla fija en `analysis/benchkit/report.py`.

*Corrección tras la revisión del hito 4.* La primera regla comparaba escalas distintas: un salto de precisión de 1 % a 3 % le ganaba a un estrangulamiento real del 30 %, y un decode sin diferencia detectable podía salir como "1.03x más rápido". Ahora todos los candidatos se miden igual: la distancia, en log, entre el extremo conservador de su intervalo y lo que se esperaría ingenuamente (4 bit más rápido en proporción a la memoria, nada de estrangulamiento, misma precisión). Antes de comparar, cada intervalo se ensancha por el número de candidatos (Bonferroni), porque el titular es el máximo de muchos y el máximo de muchos intervalos al 95 % casi siempre exagera.

## Lo que no se decidió aquí

Qué iPhone se usa. B argumentó que debería ser el más modesto que una app pretendería soportar y no el más nuevo, y los otros dos estuvieron de acuerdo. El harness registra el modelo exacto, así que la decisión es del dueño del repo y queda escrita en cada fila.
