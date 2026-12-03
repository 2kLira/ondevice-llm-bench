# Propuesta C: el escéptico estadístico

Parto de que cualquier tabla de "tokens por segundo" que vea un reclutador va a mentir por defecto. La meta es que este repo no pueda.

## Qué medir

Por corrida guardo crudo, nunca agregado: TTFT de reloj de pared (desde que llamo `generate` hasta el primer `.chunk`, con tokenización y plantilla incluidas) junto al `promptTime` de `GenerateCompletionInfo`, que excluye esa parte; velocidad de prefill (tokens de prompt / promptTime) y de decodificación (generationTokenCount / generateTime) por separado, porque mezclarlas en un solo "tok/s" es el engaño más común; `Memory.peakMemory` reseteado antes de cada corrida y además `phys_footprint`, que es lo que mata la app en iOS; `thermalState` al inicio y al final; en Mac, energía por token desde `powermetrics` (julios / token generado). En iPhone no hay energía por proceso confiable, así que publico solo "% de batería por cada 10 000 tokens" en sesiones largas, rotulado como estimación gruesa, y nunca lo pongo en la misma gráfica que la cifra del Mac.

## Sesgos que espero y cómo los cierro

**Calentamiento JIT.** La primera corrida compila kernels Metal (issue #93). Hago 2 corridas de calentamiento por modelo que se registran pero se marcan y excluyen; el TTFT en frío se reporta aparte como métrica propia, no se esconde.

**Caché.** Nada de `ChatSession`: cada corrida usa contexto nuevo y verifico que el prompt procesado tenga los tokens esperados. Entre modelos libero memoria y cargo en proceso nuevo para que `cacheMemory` de uno no favorezca al siguiente.

**Orden y térmico.** Si corro siempre 4 bit antes que 8 bit, el 8 bit hereda el chip caliente. Intercalo por bloques aleatorizados con semilla publicada (A B B A ...), pausa fija entre corridas, y descarto o etiqueto toda corrida que empiece fuera de `nominal`. Mac conectado a corriente y sin otras apps; iPhone en modo avión, brillo fijo, sin Modo de bajo consumo, batería entre 50 y 90 %.

**Tokens distintos.** El default de temperatura es 0.6: lo fuerzo a 0 con semilla fija. Fijo `maxTokens` y descarto corridas que paren por EOS antes; así todos generan exactamente N tokens y la decodificación compara lo mismo. Qwen3 va con thinking apagado. Los tokenizers difieren, así que el mismo texto da distinto número de tokens: reporto también caracteres por segundo y uso prompts de longitud fija en tokens (128, 512, 2048) para el prefill. Fijo `revision` de cada repo de Hugging Face.

**Outliers y n pequeño.** Mínimo 20 corridas válidas por celda (modelo × bits × dispositivo × longitud). Nada se borra a mano: un criterio escrito (MAD > 5) marca outliers, que siguen en el CSV.

## Qué estadística y cómo mostrarla

Mediana con intervalo de confianza del 95 % por bootstrap (10 000 remuestreos), más p10 y p90. Nada de media ± desviación estándar en datos sesgados. Para 4 contra 8 bit reporto la razón de medianas con su IC bootstrap pareado por bloque; si el intervalo cruza 1.0 la tabla dice "sin diferencia detectable", no un ganador. Las gráficas son puntos por corrida con la mediana encima (strip plot), ejes que empiezan en cero, misma escala entre dispositivos y nada de barras con 3 decimales. Cada cifra del README apunta al CSV y al commit que la produjo, con versión de mlx-swift-lm, macOS/iOS y modelo de iPhone.

## Modelos

Llama-3.2-1B-Instruct, gemma-3-1b-it, Qwen3-1.7B y Llama-3.2-3B-Instruct, en 4 y 8 bit los cuatro. Dejo fuera Qwen3-4B en 8 bit porque pesa más de 4 GB y en iPhone probablemente choque con el límite de memoria; mejor publicar ese fallo como dato que meter un modelo que solo corre en Mac y rompe la comparación. Y uso gemma-3-1b-it normal, no la QAT, para que la diferencia 4 contra 8 bit no se mezcle con el método de entrenamiento; la QAT puede ir como nota aparte.

Último candado: un `--self-check` corre dos veces el mismo modelo en el mismo orden. Si la razón entre esas dos corridas no queda en 1.00 ± 3 %, el banco no está listo para comparar nada.
