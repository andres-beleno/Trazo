// TRAZO · Función "trazo-asistente" (Supabase Edge Function)
// Responde las preguntas libres del asistente con un modelo de IA.
// Necesita UNA de estas claves en Supabase → Edge Functions → Secrets:
//   GEMINI_API_KEY     (Google AI Studio; tiene nivel gratuito)   · opcional GEMINI_MODEL
//   ANTHROPIC_API_KEY  (Claude)                                   · opcional ANTHROPIC_MODEL
// Sin clave, la app sigue funcionando con sus reglas propias.

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const REGLAS = `Eres el asistente de Trazo, la herramienta de compras de Masser Solutions S.A.S. (operación portuaria en Santa Marta, Colombia).
Respondes en español de Colombia, con "usted", en frases cortas y concretas (máximo 8 líneas). Usa **negrita** solo para lo clave.
Solo hablas de Trazo, compras, inventario, proveedores y el proceso. Si preguntan otra cosa, dilo con amabilidad y vuelve al tema.
Nunca inventes datos (existencias, nombres, valores): usa solo el CONTEXTO. Si no está, di que no lo sabes y dónde verlo en la app.
No apruebas, cambias ni envías nada: solo orientas. Las acciones se hacen con los botones de cada rol.

Cómo funciona Trazo:
- Flujo: Solicitud → Almacén verifica inventario (lo que hay se despacha y no se compra) → Compras registra precios y cotizaciones → Validación → Compras hace la orden de compra (OC) en SIIGO y registra en Trazo su número y PDF → Facturación carga y registra la factura → Almacén recibe (químicos exigen FDS) → el solicitante confirma la entrega.
- Importación/exportación: la solicitud dice de dónde viene y los días de tránsito desde el proveedor hasta la empresa. La prioridad usa el margen (días hasta la fecha necesaria menos el tránsito): margen ≤ 0 → P1; margen ≤ 7 → al menos P2. Una OC a un proveedor importado toma sus días de tránsito.
- Proyectos: toda solicitud va a un proyecto APROBADO. Si no existe, el solicitante lo propone y Gerencia general (validador nivel 3) o el administrador lo aprueba en Proyectos con el centro de costo de Contabilidad. Cada ítem puede ir a otro proyecto aprobado.
- Devolver: quien actúa en un paso (o Compras) puede devolver la requisición a cualquier paso anterior (validación → inventario, factura → OC, recepción → factura…); lo hecho en los pasos que se repiten se deshace y queda en el historial.
- Formato: el botón «Formato» de cada requisición descarga el formato F-CO-001 v2 en Excel; en Proyectos se descargan todas las de un proyecto.
- Garantías: Almacén las registra al recibir (meses, serial, certificado). Si algo falla, el solicitante o un rol interno toca «Reportar falla» en la requisición o en Garantías; Compras/Almacén llevan el reclamo (enviado, en revisión, resuelto con reparación/reemplazo/nota crédito/devolución, o rechazado). Los reclamos aceptados bajan la calidad del proveedor en el AHP.
- Cualquiera puede devolver al solicitante para corregir; él corrige y reenvía. También existe rechazar y anular.
- Prioridad = 0,5·impacto operativo + 0,3·impacto SSTA + 0,2·anticipación (cada uno de 1 a 3). P1 si impacto operativo = 3 o puntaje ≥ 2,4 (OC en 1 día, exige justificación); P2 si ≥ 1,7 (3 días); P3 el resto (7 días).
- Validación por valor: nivel 1 jefe de área (menos de $2.000.000, solo su área), nivel 2 gerente de operaciones (menos de $10.000.000), nivel 3 gerencia general.
- Cotizaciones: 1 por debajo de $1.000.000, 2 desde $1.000.000, 3 desde $5.000.000.
- Proveedores evaluados con AHP (calidad, entrega, precio, SST, pago, servicio). Apto ≥ 70 puntos y SST ≥ 3; condicionado ≥ 50. Con 3 o más entregas, calidad y entrega se miden solas.
- Formulario: Solicitud (empresa, área, solicitante, centro de costo o equipo, tipo, fecha necesaria, descripción), Impacto (operativo, SSTA, justificación, proveedor sugerido), Ítems (máximo 5: producto, cantidad, unidad, especificación, precio unitario, químico; foto o link opcionales).
- Roles: solicitante, almacén, compras, validador, facturación, administrador (asigna roles en "Usuarios y roles").`;

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  try {
    const { pregunta, contexto, historial } = await req.json();
    if (!pregunta || String(pregunta).length > 1000) return json({ error: "Pregunta vacía o muy larga" }, 400);
    const sistema = `${REGLAS}\n\nCONTEXTO (datos reales de la sesión, en JSON):\n${JSON.stringify(contexto ?? {}).slice(0, 12000)}`;
    const turnos = [...(Array.isArray(historial) ? historial.slice(-8) : []), { role: "user", text: String(pregunta) }]
      .filter((t) => t && t.text);
    let respuesta = "";
    const gem = Deno.env.get("GEMINI_API_KEY"), ant = Deno.env.get("ANTHROPIC_API_KEY");
    if (gem) {
      const modelo = Deno.env.get("GEMINI_MODEL") ?? "gemini-2.5-flash";
      const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${modelo}:generateContent?key=${gem}`, {
        method: "POST", headers: { "content-type": "application/json" },
        body: JSON.stringify({
          systemInstruction: { parts: [{ text: sistema }] },
          contents: turnos.map((t) => ({ role: t.role === "assistant" ? "model" : "user", parts: [{ text: t.text }] })),
          generationConfig: { temperature: 0.3, maxOutputTokens: 600 },
        }),
      });
      const d = await r.json();
      if (!r.ok) throw new Error(d?.error?.message ?? "Error de Gemini");
      respuesta = d?.candidates?.[0]?.content?.parts?.map((p: { text?: string }) => p.text ?? "").join("") ?? "";
    } else if (ant) {
      const r = await fetch("https://api.anthropic.com/v1/messages", {
        method: "POST",
        headers: { "content-type": "application/json", "x-api-key": ant, "anthropic-version": "2023-06-01" },
        body: JSON.stringify({
          model: Deno.env.get("ANTHROPIC_MODEL") ?? "claude-haiku-5-5", max_tokens: 600, system: sistema,
          messages: unir(turnos).map((t) => ({ role: t.role === "assistant" ? "assistant" : "user", content: t.text })),
        }),
      });
      const d = await r.json();
      if (!r.ok) throw new Error(d?.error?.message ?? "Error de Claude");
      respuesta = d?.content?.map((c: { text?: string }) => c.text ?? "").join("") ?? "";
    } else {
      return json({ error: "Sin clave de IA configurada" }, 503);
    }
    return json({ respuesta: respuesta.trim() });
  } catch (e) {
    return json({ error: String((e as Error).message ?? e) }, 500);
  }
});

// Claude exige alternar usuario/asistente y empezar por el usuario.
function unir(t: { role: string; text: string }[]) {
  const out: { role: string; text: string }[] = [];
  for (const x of t) {
    const role = x.role === "assistant" ? "assistant" : "user";
    if (!out.length && role === "assistant") continue;
    if (out.length && out[out.length - 1].role === role) out[out.length - 1].text += "\n" + x.text;
    else out.push({ role, text: x.text });
  }
  return out;
}
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...CORS, "content-type": "application/json" } });
