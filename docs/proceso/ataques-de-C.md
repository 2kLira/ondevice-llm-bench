# Ataques del agente C

## Contra A

**1. El cronometraje por paso rompe el pipeline que se quiere medir.** `TokenIterator.next()` (Evaluate.swift, alrededor de la línea 1460) devuelve el token *anterior* y deja el siguiente encolado con `asyncEval`: la CPU arma el paso n+1 mientras la GPU calcula el n. A "fuerza `eval` del token" dentro de cada paso cronometrado, así que serializa CPU y GPU. El decode publicado saldría sistemáticamente más bajo que lo que obtiene una app real con `generate`, El sesgo crece en los modelos de 1B, donde armar el grafo es una fracción mayor del paso.

**2. La verificación cruzada del 3 % no se puede hacer.** `GenerateCompletionInfo` lo produce el bucle de `generate` (Evaluate.swift, alrededor de 2160 a 2226), no `TokenIterator`. Si el decode se hace iterando el iterador a mano, no existen `promptTime` ni `generateTime` contra los cuales comparar. El candado anunciado nunca marca nada.

**3. n=10 con IC bootstrap y `peakMemory` reseteado solo entre modelos.** Con 10 muestras, el bootstrap percentil se queda corto en cobertura (un IC "del 95 %" cubre de verdad cerca del 88 al 90 %), así que los intervalos se ven más angostos de lo que son. Además, el pico se resetea por modelo, pero cada modelo corre en tres longitudes en orden aleatorio, así que el pico de la corrida de 2048 tokens queda pegado a las de 128. La columna "peak MLX" por longitud reportaría el máximo de todo el bloque. A eso se suma que `powermetrics -i 100` no puede resolver un prefill de 128 tokens que en el M5 termina en menos de 100 ms: el J/token de prefill corto sale de una sola muestra o de ninguna.

## Contra B

**1. `ChatSession` hace que cada modelo responda a un prompt distinto.** Con temperatura 0 y tope de 300 tokens, cada modelo (y cada cuantización) genera respuestas de largo distinto. Para el turno 4, el historial de Llama-3B en 8 bit puede ser cientos de tokens más largo que el de gemma en 4 bit. El TTFT y el decode de "turnos siguientes" comparan contextos diferentes, y el `cachedPromptTokenCount` también cambia. Un 8 bit más escueto saldría "más rápido" sin que el kernel tenga nada que ver.

**2. p90 con n=5 es solo el máximo.** Con 5 muestras, el p90 interpolado queda entre la 4.ª y la 5.ª observación: es prácticamente el outlier. La celda que decide el semáforo, TTFT p90, la fijaría una sola corrida con un hiccup del sistema.

**3. La regla de calidad mide ruido.** Con 30 tareas, cada una vale 3.3 puntos. Si ambos aciertan alrededor del 80 %, el error estándar de la diferencia entre dos proporciones es de unos 10 puntos. El umbral de "menos de 5 puntos" queda dentro del ruido, así que la regla elegiría 4 bit casi siempre, que es justo lo que decía querer evitar. Además, 8 variantes por 5 repeticiones por 20 minutos suman más de 13 horas de batería. Esas sesiones empiezan con carga y temperatura del cuerpo distintas, sin ningún orden aleatorizado declarado, así que el "minuto 15" de las últimas variantes hereda otro estado del dispositivo.

## Lo que hacen mejor que yo

A: la prueba sostenida de 10 minutos con la caída de tok/s y la frontera tok/s contra memoria (a mí me faltaban). B: la verificación de calidad entre 4 y 8 bit (bien dimensionada, es necesaria para no recomendar 4 bit a ciegas), el margen contra `os_proc_available_memory()` y probar en el iPhone más modesto, no en el más nuevo.
