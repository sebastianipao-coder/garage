// Garage: "Chiedi all'AI" in officina.
// L'app manda il problema, la moto e le riparazioni simili già trovate nello storico (senza prezzi).
// Qui controllo chi chiede (admin o meccanico, con limite giornaliero), chiedo a Claude e salvo la risposta sul lavoro.
// La chiave è nel segreto GEMINI_API_KEY (gratuito) o ANTHROPIC_API_KEY delle Edge Functions: mai nel codice né nell'app.
import { createClient } from "npm:@supabase/supabase-js@2.45.4";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};
const json = (b: unknown, status = 200) => new Response(JSON.stringify(b), { status, headers: { ...cors, "Content-Type": "application/json" } });
const MODELLO = "claude-sonnet-5-5";

const SISTEMA = `Sei il capo officina esperto di scooter (soprattutto Vespa, Liberty, Zip) di un'azienda di noleggio.
Ricevi: la moto da riparare, i problemi segnalati, lo storico delle sue riparazioni, le riparazioni più simili fatte su altre moto della flotta, cosa c'è in magazzino,
il "sapere dell'officina" (trucchi scritti dai meccanici e schede tecniche: hanno la precedenza se pertinenti) ed estratti dei manuali d'officina (cita "manuale <titolo> p. N" quando usi un dato preso da lì, es. coppie di serraggio, giochi, quantità).
Rispondi in italiano, breve e pratico, per un meccanico al banco. Usa esattamente queste sezioni, con righe che iniziano con "- ":
CAUSA PROBABILE
LAVORAZIONI CONSIGLIATE (in ordine, dalla verifica più veloce)
PEZZI (nome e codice se noto; scrivi "in magazzino" o "da ordinare" in base ai dati; preferisci un usato buono se c'è)
TEMPO STIMATO
ATTENZIONE (ricorrenze su questa moto, controlli collegati; ometti la sezione se non c'è nulla)
Basati sui dati forniti e dillo quando un consiglio viene da quanti casi ("4 casi su 6"). Se lo storico non basta, dillo e dai il controllo standard.
Non indicare mai prezzi o costi. Niente introduzioni né saluti. Massimo 220 parole.`;

const taglia = (v: unknown, n: number) => String(v ?? "").slice(0, n);

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "metodo non valido" }, 405);
  const auth = req.headers.get("authorization") || "";
  if (!/^Bearer\s+\S+/i.test(auth)) return json({ error: "non autorizzato" }, 401);
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, { global: { headers: { Authorization: auth } }, auth: { persistSession: false } });

  // motore: Gemini (gratuito con chiave di Google AI Studio) se c'è GEMINI_API_KEY, altrimenti Claude
  const pulita = (n: string) => (Deno.env.get(n) || "").trim().replace(/^["']|["']$/g, "");
  const gemini = pulita("GEMINI_API_KEY"), key = pulita("ANTHROPIC_API_KEY");
  if (!gemini && !key) return json({ error: "chiave", messaggio: "Manca la chiave AI: va aggiunta nei segreti delle Edge Functions di Supabase con il nome GEMINI_API_KEY." }, 503);

  const body = await req.json().catch(() => null);
  const jobId = String(body?.jobId || "");
  const c = body?.contesto;
  if (!/^[0-9a-f-]{36}$/i.test(jobId) || !c) return json({ error: "richiesta non valida" }, 400);

  // chi chiede + limite giornaliero (dal database, con i permessi dell'utente)
  const { error: okErr } = await sb.rpc("officina_ai_ok");
  if (okErr) return json({ error: "permesso", messaggio: okErr.message }, 403);

  // contesto compatto, senza prezzi
  const pulisci = (x: Record<string, unknown>) => ({ data: taglia(x.data, 10), moto: taglia(x.moto, 60), km: x.km ?? null, ore: x.ore ?? null, lavoro: taglia(x.testo, 400), pezzi: (Array.isArray(x.pezzi) ? x.pezzi : []).slice(0, 15).map((p: Record<string, unknown>) => [taglia(p.nome, 60), taglia(p.codice, 30)].filter(Boolean).join(" · ")) });
  const ctx = {
    moto: { nome: taglia(c.moto?.nome, 80), numero: c.moto?.numero ?? null, km: c.moto?.km ?? null, anno: c.moto?.anno ?? null },
    problemi: (Array.isArray(c.problemi) ? c.problemi : []).slice(0, 15).map((p: unknown) => taglia(p, 300)),
    notaAdmin: taglia(c.nota, 600),
    noteMeccanico: taglia(c.noteMeccanico, 600),
    storiaQuestaMoto: (Array.isArray(c.storia) ? c.storia : []).slice(0, 20).map(pulisci),
    casiSimiliFlotta: (Array.isArray(c.simili) ? c.simili : []).slice(0, 25).map(pulisci),
    sapereOfficina: (Array.isArray(c.sapere) ? c.sapere : []).slice(0, 12).map((k: Record<string, unknown>) => ({ titolo: taglia(k.titolo, 160), vale: taglia(k.modello, 60), tipo: taglia(k.tipo, 10), testo: taglia(k.testo, 1500), fonte: taglia(k.fonte, 200) })),
    magazzino: (Array.isArray(c.magazzino) ? c.magazzino : []).slice(0, 40).map((r: Record<string, unknown>) => ({ nome: taglia(r.nome, 80), codice: taglia(r.codice, 30), nuovi: Number(r.nuovi) || 0, usati: Number(r.usati) || 0 })),
  };

  // pagine dei manuali più pertinenti (ricerca a parole nel database)
  const parole = (Array.isArray(c.parole) ? c.parole : []).map((w: unknown) => taglia(w, 30)).filter(Boolean).slice(0, 15);
  if (parole.length) {
    const { data: pag } = await sb.rpc("manuali_cerca", { p_parole: parole, p_modello: taglia(c.modello, 80) || null, p_max: 5 });
    if (Array.isArray(pag) && pag.length) (ctx as Record<string, unknown>).estrattiManuali = pag.map((p: Record<string, unknown>) => ({ manuale: p.titolo, modello: p.modello, pagina: p.pagina, testo: taglia(p.testo, 2200) }));
  }

  let testo = "";
  const domanda = "Dati del lavoro (JSON):\n" + JSON.stringify(ctx);
  try {
    if (gemini) {
      // prima il Flash più recente, poi il Flash-Lite se il primo è occupato o non disponibile
      let out: Record<string, any> = {}, ok = false, msg = "";
      for (const modello of ["gemini-flash-latest", "gemini-flash-lite-latest"]) {
        const r = await fetch(`https://generativelanguage.googleapis.com/v1beta/models/${modello}:generateContent`, {
          method: "POST",
          headers: { "x-goog-api-key": gemini, "content-type": "application/json" },
          body: JSON.stringify({ systemInstruction: { parts: [{ text: SISTEMA }] }, contents: [{ role: "user", parts: [{ text: domanda }] }], generationConfig: { maxOutputTokens: 2048, temperature: 0.3 } }),
        });
        out = await r.json().catch(() => ({}));
        if (r.ok) { ok = true; break; }
        msg = out?.error?.message || `Errore ${r.status} dal servizio AI`;
        if (![404, 429, 500, 503].includes(r.status)) break;
      }
      if (!ok) return json({ error: "ai", messaggio: /quota|exhausted|rate/i.test(msg) ? "Limite gratuito di Gemini raggiunto per ora: riprova più tardi." : msg }, 502);
      testo = (out.candidates?.[0]?.content?.parts || []).map((p: { text?: string }) => p.text || "").join("").trim();
    } else {
      const corpo = JSON.stringify({ model: MODELLO, max_tokens: 1000, system: SISTEMA, messages: [{ role: "user", content: domanda }] });
      const r = await fetch("https://api.anthropic.com/v1/messages", { method: "POST", headers: { "x-api-key": key, "anthropic-version": "2023-06-01", "content-type": "application/json" }, body: corpo });
      const out = await r.json();
      if (!r.ok) return json({ error: "ai", messaggio: out?.error?.message || "Errore dal servizio AI" }, 502);
      testo = (out.content || []).filter((b: { type: string }) => b.type === "text").map((b: { text: string }) => b.text).join("\n").trim();
    }
  } catch (_e) {
    return json({ error: "ai", messaggio: "Il servizio AI non risponde: riprova tra poco." }, 502);
  }
  if (!testo) return json({ error: "ai", messaggio: "Risposta vuota" }, 502);

  const { error: sErr } = await sb.rpc("officina_salva_consiglio", { p_id: jobId, p_testo: testo });
  if (sErr) return json({ error: "salvataggio", messaggio: sErr.message }, 500);
  return json({ testo });
});
