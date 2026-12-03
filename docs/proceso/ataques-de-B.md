# Ataques de B (producto iOS)

## Propuesta A

**1. Sin calidad, la decisión 4 contra 8 bit ya viene tomada.** La decodificación está limitada por ancho de banda de memoria: Llama-3.2-1B pesa unos 0.7 GB en 4 bit y unos 1.3 GB en 8 bit, así que 4 bit sale de 1.6 a 1.8 veces más rápido y con la mitad de memoria en todas las celdas. Con solo métricas de velocidad, la tabla de A recomienda 4 bit siempre, también en el caso en que el 1B en 4 bit rompe el JSON que la app necesita. A contesta la decisión central sin datos.

**2. El control térmico deja fuera lo que vive el usuario.** A espera a `nominal`, enfría 60 s y descarta toda corrida que llegue a `serious`. Así la tabla maestra solo tiene números con el chip frío. Un iPhone baja frecuencias a los pocos minutos de carga continua, y la prueba sostenida de 10 minutos es una sola corrida por variante que no entra en la tabla. Escenario: Llama-3B en 8 bit sale verde con el chip frío y en el minuto 8 cae por debajo de la velocidad de lectura. A lo mete en la app.

**3. La batería se contradice.** A descarta `UIDevice.batteryLevel` porque su granularidad lo vuelve ruido y luego publica el Δ% de un único test de 10 minutos. En 10 minutos un 1B gasta pocos puntos de batería, así que el delta queda del mismo orden que el escalón de medida y n=1 no da intervalo. Y con brillo mínimo y modo avión, que no es como se usa un chat.

## Propuesta C

**1. Un bug de diseño deja celdas vacías.** C usa temperatura 0 y descarta las corridas que paran por EOS antes de `maxTokens`. Con decodificación greedy la salida es determinista: si un modelo emite EOS en el token 180 con un prompt dado, lo va a hacer en las 20 corridas, y esa celda nunca junta datos válidos. El paro existe en el código: `Evaluate.swift:2182` corta cuando `stopTokenIds.contains(token)`. Hace falta forzar la longitud, como hace A, en lugar de descartar. (La semilla tampoco sirve de nada con temperatura 0.)

**2. Que una diferencia sea significativa no quiere decir que se note.** Con 20 corridas y un CV cercano al 3 %, el IC de la razón de medianas mide alrededor de ±1.5 %. Contra una diferencia esperada de 1.6x, nunca va a cruzar 1.0. El aparato confirma lo obvio y no contesta la pregunta de producto: ¿40 contra 65 tok/s se nota si los dos están arriba de 15? No hay umbrales perceptibles ni medida de calidad, la misma falla 1 de A.

**3. La matriz no se puede correr en el iPhone y además excluye el uso sostenido.** Son 4 modelos × 2 bits × 3 longitudes × 20 corridas: 480 corridas válidas por dispositivo, más calentamiento, un proceso nuevo por modelo y descarte de todo lo que no empiece en `nominal`. Las corridas de 2048 tokens calientan el teléfono, así que buena parte se descarta y se repite durante horas con la batería bajando de 90 a 50 %, que es la ventana que C exige. Encima no hay ninguna prueba de degradación sostenida: el número que decide si un modelo sirve en un teléfono no aparece. Y saca Qwen3-4B por "probablemente" no caber, cuando un OOM medido sería justo el dato del techo.

## Lo que hacen mejor que yo

C mide TTFT de reloj de pared con tokenización y plantilla incluidas, y su `--self-check` es un candado barato que me falta. Tiene razón en que mi gemma QAT mezcla el método de entrenamiento con la cuantización. A cruza su cronómetro contra `GenerateCompletionInfo` con una tolerancia del 3 % y aleatoriza el orden, y yo debería adoptar las dos cosas.
