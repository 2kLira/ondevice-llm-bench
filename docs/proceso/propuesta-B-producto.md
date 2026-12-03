# Propuesta B: medir lo que nota el usuario

Una cifra solo entra al repo si cambia una de cuatro decisiones: qué modelo meto en la app, en qué cuantización, a partir de qué iPhone lo ofrezco y con qué límites (largo de contexto, de respuesta, de sesión).

## Qué medir

**Tiempo hasta ver texto.** TTFT con un prompt realista de 600 a 1500 tokens (system prompt más historial). Umbrales: menos de 0.5 s se siente instantáneo, hasta 1.5 s es aceptable, más de 3 s el usuario cree que se trabó. Reporto p50 y p90: la gente recuerda la peor espera. En Qwen3 cuenta como primer token el primero visible, con thinking apagado; si se deja encendido, el razonamiento oculto es latencia pura.

**Velocidad sostenida, no pico.** tok/s de decodificación al minuto 1 y al minuto 15 de uso continuo. Leemos a unos 5 a 8 tok/s; por debajo de 8 la app se siente más lenta que mi lectura, arriba de 15 se siente fluida, arriba de 30 ya no se nota. Decide el del minuto 15: el iPhone se calienta y baja frecuencias.

**Arranque en frío.** Desde abrir la app hasta la primera respuesta: carga de pesos más la compilación JIT de kernels Metal de la primera corrida (issue #93). Si pasa de 5 s necesito pantalla de carga o precalentar en segundo plano.

**Margen contra jetsam.** `phys_footprint` pico frente a `os_proc_available_memory()` en el iPhone. `Memory.peakMemory` de MLX solo como desglose, porque el sistema mata la app por la huella total. Un modelo que deja menos de 500 MB de margen queda en rojo aunque corra.

**Batería y calor como costo por uso.** Porcentaje de batería gastado en una sesión de 20 minutos de chat, y en qué minuto `thermalState` pasa a serious. En Mac, julios por respuesta de 250 tokens con `powermetrics`.

**Calidad mínima para 4 contra 8 bit.** Sin esto, 4 bit gana siempre. Un set fijo de 30 tareas verificables por script (extraer campos a JSON válido, seguir un formato) en español e inglés. Si 4 bit pierde menos de 5 puntos frente a 8 bit, se queda 4 bit.

**Inútil para mí:** tok/s pico con caché caliente y prompt de 10 tokens, temperatura en grados (iOS no la da y el usuario no la ve), promedios sin percentiles, y usar el M5 como proxy del iPhone. El Mac sirve como techo y laboratorio de energía.

## Cómo medirlo como se usa

Build Release, iPhone desconectado del cargador, brillo fijo al 50%, Low Power Mode apagado (más una corrida con él encendido), app en primer plano, reinicio del teléfono antes de cada modelo. El guion es una conversación de 6 turnos con `ChatSession`, porque reutilizar KV cache es el uso real: reporto el primer turno y los siguientes por separado. Después, un loop de 20 minutos con pausas de 10 s entre respuestas (alguien leyendo). Respuestas limitadas a 300 tokens, temperatura 0, revisión del repo de Hugging Face fijada por commit. Cinco repeticiones; la primera corrida se reporta aparte como arranque en frío. La app escribe un JSON por corrida y un script genera todo.

## Qué mostrar

Arriba del README, una tabla semáforo por dispositivo: modelo y cuantización en filas; TTFT p90, tok/s al minuto 15, margen de memoria, batería por 20 minutos, calidad y un veredicto (verde, amarillo, rojo) con el umbral que lo causó. Debajo, tres gráficas: dispersión calidad contra tok/s sostenidos con una franja sombreada "más lento que leer"; línea de tok/s en el tiempo con bandas de `thermalState`; barras de huella de memoria contra la línea de memoria disponible del iPhone. Quien decide lee la tabla; las gráficas explican por qué.

## Modelos

gemma-3-1b-it (4 bit, 8 bit y la variante QAT, que es justo la pregunta de si 4 bit bien hecho iguala a 8), Qwen3-1.7B, Llama-3.2-3B y Qwen3-4B. Los cuatro en 4 y 8 bit. Qwen3-4B en 8 bit probablemente no cabe con margen en un iPhone de 8 GB sin el entitlement de memoria ampliada; eso marca el techo. El iPhone de prueba debería ser el más modesto que la app pretende soportar, no el más nuevo.
