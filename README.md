# Garage – Moto e Ricambi

Web app per gestire le proprie moto e il magazzino ricambi, utilizzabile da qualsiasi dispositivo (telefono, tablet, computer).

## Funzioni

- **Moto**: scheda con numero, sede, stato (attiva, in officina, ferma, venduta, demolita), marca, modello, anno, targa, telaio e km; sede, stato, chiavi (scorta e master) e storico degli spostamenti tra sedi; ricerca e filtri per sede, stato e chiavi; bollo esente per i 50cc; scadenze di assicurazione, bollo e revisione evidenziate a 30 giorni; storico manutenzione con costi; documenti allegati (libretto, fatture, manuali).
- **Calendario**: il pulsante "Calendario" offre un abbonamento che si aggiorna da solo (iPhone, Google Calendar); "Aggiungi al calendario" scarica invece un file `.ics` con le scadenze e due promemoria (30 e 7 giorni prima), da aprire con il calendario di iPhone, Android o computer.
- **Ricambi**: nome libero, codice, quantità, prezzo e fornitore, con ricerca e valore totale del magazzino.
- **Report**: spese per moto, per tipo di intervento e per anno; valore del magazzino per fornitore.

## Come è fatta

- Pagina statica (`index.html`) pubblicata con GitHub Pages.
- Dati, accesso e file su [Supabase](https://supabase.com) (piano gratuito).
- Sul telefono si può aggiungere alla schermata Home (Safari → Condividi → Aggiungi alla schermata Home) e si apre come un'app.

## Accesso e collaboratori

- Nell'app, il pulsante **Invita** mostra il link di invito da mandare ai collaboratori: aprendolo creano il proprio account e vedono subito i dati.
- **Disattiva e crea nuovo link** rende inutilizzabile il link precedente (gli account già creati restano attivi).
- Chi si registra senza un link valido non vede nessun dato.
- Si possono anche creare utenti dal pannello Supabase (Authentication → Users → Add user) e abilitarli con:
  `insert into public.membri (user_id) select id from auth.users where email = 'email@esempio.it';`
- Per togliere l'accesso a qualcuno: `delete from public.membri where user_id = (select id from auth.users where email = 'email@esempio.it');`

## Rifare la configurazione da zero

1. Crea un progetto su Supabase.
2. In **SQL Editor** esegui il contenuto di `schema.sql`.
3. Esegui anche `invito.sql`. In **Authentication → Sign In / Providers** lascia attivo "Allow new users to sign up" e disattiva "Confirm email".
4. In `config.js` inserisci il Project URL e la chiave **anon public** (Settings → API Keys). Non usare mai la chiave `service_role`.
5. Pubblica il repository con GitHub Pages (Settings → Pages → branch `main`, cartella `/`).

## Senza rete

L'app si apre e mostra i dati anche senza connessione (copia salvata sul dispositivo). Le modifiche fatte offline restano in attesa e vengono inviate da sole quando torna la rete. Caricare o aprire documenti richiede la connessione.

## Ricambi e riparazioni

Quando registri un intervento puoi indicare i ricambi usati (dal magazzino) e le quantità: vengono scalati automaticamente. Modificando l'intervento il magazzino si corregge; eliminandolo i ricambi tornano disponibili. Se non indichi il costo, viene calcolato dai prezzi dei ricambi usati.

## Check mensile

Sezione **Check** (per ora per il punto vendita BO): stessa tabella del foglio cartaceo (numero moto, km, targa, ultimo tagliando, controlli Sì/No, altre problematiche). Al salvataggio aggiorna km e ultimo tagliando della moto; ogni "No" diventa un problema aperto ("Da sistemare") e parte una notifica a chi ha le notifiche attive. Con "Risolvi" si registra l'intervento (anche con ricambi) e il problema si chiude. Per aggiungere altri punti vendita: costante `CHECK_SEDI` in `index.html`.

## Ruoli

- **Amministratore**: vede e modifica tutto, gestisce utenti e inviti (pulsante "Utenti").
- **Gestore di punto vendita** (BO, EP, PE, RU, SB): vede solo le moto del suo punto vendita (in lettura) e fa i check. I permessi sono applicati nel database (RLS), non solo nell'app.
- **Famiglia / Nessun accesso**: account senza accesso ai dati.
Ogni punto vendita ha il suo link di invito (sezione Utenti). Migrazione: `ruoli.sql`.
