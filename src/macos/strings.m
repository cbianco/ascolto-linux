#import "strings.h"
#include <stdlib.h>

static NSString* gLanguage;           /* "it" or "en" */
static NSString* gPreference = @"system"; /* "system", "it" or "en" */

static NSDictionary<NSString*, NSString*>* Italian(void) {
    static NSDictionary* table;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        table = @{
            /* Settings pages */
            @"Call folder": @"Cartella delle call",
            @"Audio, transcripts, recaps and live translations.": @"Audio, trascrizioni, riassunti e traduzioni live.",
            @"Change…": @"Cambia",
            @"Change folder…": @"Cambia cartella",
            @"Open folder…": @"Apri cartella",
            @"Open Settings…": @"Impostazioni…",
            @"Allow…": @"Consenti…",
            @"Automatic monitoring": @"Monitoraggio automatico",
            @"Microphone activity from call apps starts recording. The menu bar stays the main shortcut.": @"Ascolto rileva le call dalle app di comunicazione e avvia la registrazione. La menu bar resta la scorciatoia principale.",
            @"Start automatically": @"Avvia automaticamente",
            @"Show introduction again": @"Rivedi introduzione",
            @"Auto-detect picks the language of each turn. Language packs are managed by macOS.": @"L’auto-detect sceglie la lingua di ogni turno. I pacchetti lingua sono gestiti da macOS.",
            @"Live panel": @"Pannello live",
            @"Call audio": @"Audio delle call",
            @"Keeps a stereo copy of each call. The transcript stays even without audio.": @"Salva una copia stereo di ogni call. Il testo resta anche senza audio.",
            @"Keep call audio after transcription": @"Mantieni l’audio dopo la trascrizione",
            @"M4A · left is the microphone, right is the call · about 21 MB/hour.": @"M4A · sinistra microfono, destra call · circa 21 MB/ora.",
            @"Temporary local audio uses about 461 MB/hour until transcription finishes. Failed or cancelled jobs retain audio for retry.": @"L’audio temporaneo occupa circa 461 MB/ora fino a fine trascrizione. I job falliti o annullati conservano l’audio per riprovare.",
            @"Audio sources": @"Sorgenti audio",
            @"Changes apply to the next session.": @"Le modifiche valgono dalla prossima sessione.",
            @"Diagnostics": @"Diagnostica",
            @"Transcription, recap and translation status. No audio or text in the log.": @"Stato di trascrizione, riassunto e traduzione. Nessun audio o testo nel log.",
            @"Open Activity": @"Apri Attività",
            @"Legacy cloud tools": @"Strumenti cloud legacy",
            @"Separate opt-in workflow: uploads audio to OpenAI for transcription, then uses Claude CLI. Requires its existing API key and CLI setup.": @"Flusso separato su richiesta: carica l’audio su OpenAI per trascriverlo, poi usa Claude CLI. Richiede API key e CLI già configurate.",
            @"Legacy automatic cloud transcription and recap": @"Trascrizione e riassunto cloud automatici (legacy)",
            @"Legacy spoken recap (OpenAI TTS)": @"Riassunto parlato legacy (OpenAI TTS)",
            @"Generate latest legacy cloud recap": @"Genera l’ultimo riassunto cloud legacy",
            @"Archive folder": @"Cartella di archiviazione",
            @"Each call keeps transcript.md and recap.md together, with Audio, Data and Recap-history folders. Folder changes apply to new calls; existing files keep their paths.": @"Ogni call tiene insieme transcript.md e recap.md, con le cartelle Audio, Data e Recap-history. Le modifiche valgono per le nuove call; i file esistenti restano dove sono.",
            @"Latest call": @"Ultima call",
            @"Open latest call": @"Apri ultima call",
            @"Provisional recap so far": @"Riassunto provvisorio",
            @"Generate final recap": @"Genera riassunto finale",
            @"Open latest AI output…": @"Apri ultimo output AI",
            @"AI jobs": @"Job AI",
            @"No AI jobs yet.": @"Nessun job AI.",
            @"Refresh job status": @"Aggiorna stato",
            @"View activity…": @"Apri Attività",
            @"Cancel": @"Annulla",
            @"On device": @"Sul dispositivo",
            @"Cloud after calls": @"Cloud dopo le call",
            @"The local model used for the next call. Models download only on request.": @"Il modello locale usato per la prossima call. I modelli si scaricano solo su richiesta.",
            @"View comparison…": @"Confronta modelli",
            @"Small Italian sample, automatic reference; not certified accuracy. Whisper shares the reference model family.": @"Piccolo campione italiano, riferimento automatico; non è accuratezza certificata. Whisper è della stessa famiglia del riferimento.",
            @"Transcription language": @"Lingua di trascrizione",
            @"Speaker recognition": @"Riconoscimento parlanti",
            @"Custom keywords (comma separated)": @"Parole chiave (separate da virgola)",
            @"Save keywords": @"Salva parole chiave",
            @"Downloads and recognition stay on this device. Choosing a model does not enable cloud audio upload.": @"Download e riconoscimento restano sul Mac. Scegliere un modello non abilita l’invio di audio al cloud.",
            @"Optional post-call cloud transcription": @"Trascrizione cloud dopo la call (facoltativa)",
            @"OpenRouter transcription models only. ChatGPT sign-in supports text recaps. Save audio in Recording to upload the complete MIC/SYS timeline.": @"Solo modelli di trascrizione OpenRouter. L’accesso ChatGPT serve ai riassunti testuali. Salva l’audio in Registrazione per caricare la timeline MIC/SYS completa.",
            @"Local transcription only": @"Solo trascrizione locale",
            @"Refresh transcription models": @"Aggiorna modelli",
            @"Allow uploading saved MIC and SYS audio to the selected OpenRouter model": @"Consenti l’invio dell’audio MIC e SYS salvato al modello OpenRouter scelto",
            @"Transcribe complete saved audio automatically after each session": @"Trascrivi automaticamente l’audio salvato dopo ogni sessione",
            @"Save cloud preferences": @"Salva preferenze cloud",
            @"Preview latest audio upload": @"Anteprima ultimo invio",
            @"Transcribe latest saved session": @"Trascrivi ultima sessione salvata",
            @"Cloud transcription is off by default; remote speaker identity stays UNKNOWN without local evidence.": @"La trascrizione cloud è disattivata di default; i parlanti remoti restano UNKNOWN senza prove locali.",
            @"Only transcript text is sent. Audio stays on the Mac.": @"Viene inviato solo il testo trascritto. L’audio resta sul Mac.",
            @"OpenCode\nZen / Go · API key": @"OpenCode\nZen / Go · API key",
            @"OpenRouter\nAPI key": @"OpenRouter\nAPI key",
            @"OpenAI\nYour ChatGPT plan": @"OpenAI\nIl tuo piano ChatGPT",
            @"✓ Selected for recaps": @"✓ Scelto per i riassunti",
            @"Connected": @"Connesso",
            @"Not connected": @"Non connesso",
            @"Connect OpenAI": @"Connetti OpenAI",
            @"Connect OpenCode": @"Connetti OpenCode",
            @"Connect OpenRouter": @"Connetti OpenRouter",
            @"Disconnect…": @"Disconnetti…",
            @"Zen · pay as you go": @"Zen · a consumo",
            @"Go · subscription": @"Go · abbonamento",
            @"Add another ChatGPT account": @"Aggiungi un altro account ChatGPT",
            @"Manage usage ↗": @"Gestisci utilizzo ↗",
            @"Using ChatGPT plan · ": @"Piano ChatGPT in uso · ",
            @"Use an eligible personal ChatGPT plan (Plus / Pro). Your browser opens for secure sign-in.": @"Usa un piano ChatGPT personale idoneo (Plus / Pro). Il browser si apre per l’accesso sicuro.",
            @"Enter a replacement API key": @"Inserisci una nuova API key",
            @"Paste your API key": @"Incolla la tua API key",
            @"Show": @"Mostra",
            @"Verify replacement": @"Verifica nuova chiave",
            @"Verify & connect": @"Verifica e connetti",
            @"Get an API key ↗": @"Ottieni una API key ↗",
            @"Connected · Key stored in Keychain. An invalid replacement keeps the existing connection.": @"Connesso · chiave nel Portachiavi. Una chiave non valida lascia la connessione attuale.",
            @"Your key is masked and stored in the system credential manager.": @"La chiave è mascherata e salvata nel gestore credenziali di sistema.",
            @"Go is intended for coding agents. Confirm provider support before using it for call recaps.": @"Go è pensato per agenti di coding. Verifica il supporto del provider prima di usarlo per i riassunti.",
            @"Recap preferences": @"Preferenze riassunti",
            @"Choose a model": @"Scegli un modello",
            @"Connect a provider to load models": @"Connetti un provider per caricare i modelli",
            @"Refresh": @"Aggiorna",
            @"Use for recaps": @"Usa per i riassunti",
            @"Selected for recaps": @"Scelto per i riassunti",
            @"Current recap provider: ": @"Provider attuale: ",
            @"No provider selected. Recaps are off by default.": @"Nessun provider scelto. I riassunti sono disattivati.",
            @"Generate a recap after each session": @"Crea un riassunto dopo ogni sessione",
            @"Only transcript text is sent. On-device transcription and audio archives are unchanged.": @"Viene inviato solo il testo. Trascrizione locale e archivi audio restano invariati.",
            @"AI dependencies are missing. Run make recap-deps and rebuild the app bundle.": @"Mancano le dipendenze AI. Esegui make recap-deps e ricompila l’app.",
            /* Shell */
            @"Calls": @"Call",
            @"Settings": @"Impostazioni",
            @"on this Mac": @"sul Mac",
            @"Menu bar · v1.0": @"Menu bar · v1.0",
            @"Live translation": @"Traduzione live",
            @"Activity & diagnostics": @"Attività e diagnostica",
            @"General": @"Generali",
            @"AI providers": @"Provider AI",
            @"Transcription": @"Trascrizione",
            @"Recording": @"Registrazione",
            @"Storage": @"Storage",
            /* Status words */
            @"Ready": @"Pronto",
            @"Listening": @"In ascolto",
            @"In call · %@": @"In call · %@",
            @"Setup incomplete": @"Setup incompleto",
            @"Active": @"Attivo",
            @"Active (plural)": @"Attivi",
            @"Active (feminine)": @"Attiva",
            @"In use": @"In uso",
            @"Not active": @"Non attiva",
            @"Not active (masculine)": @"Non attivo",
            @"Not configured": @"Non configurati",
            @"Granted": @"Concesso",
            @"Not granted": @"Non concesso",
            @"Included": @"Incluso",
            @"Installed": @"Installato",
            @"Supported, not installed": @"Supportato, non installato",
            @"Not downloaded": @"Non scaricato",
            @"Recap ready": @"Riassunto pronto",
            @"Transcribed": @"Trascritta",
            @"Translated": @"Tradotta",
            @"Audio only": @"Solo audio",
            /* Home */
            @"Complete setup": @"Completa la configurazione",
            @"System audio is missing. You can start with microphone only.": @"Manca l’audio di sistema. Puoi iniziare in modalità solo microfono.",
            @"Open settings": @"Apri impostazioni",
            @"The checklist disappears when everything is configured.": @"La checklist scompare quando è tutto configurato.",
            @"What is missing": @"Cosa manca",
            @"Microphone": @"Microfono",
            @"System audio": @"Audio di sistema",
            @"Accessibility": @"Accessibilità",
            @"Calendar": @"Calendario",
            @"AI recaps": @"Riassunti AI",
            @"Permissions": @"Permessi",
            @"1 participant": @"1 partecipante",
            @"participants": @"partecipanti",
            @"Start manually": @"Avvia manualmente",
            @"Start recording": @"Avvia registrazione",
            @"Paused": @"In pausa",
            @"Ascolto is listening: your first call will appear here.": @"Ascolto è in ascolto: la prima call apparirà qui.",
            @"No calls yet": @"Nessuna call ancora",
            @"Tip: start manually if the app is not detected.": @"Suggerimento: avvia manualmente se l’app non viene rilevata.",
            @"Italian · Detected automatically": @"Italiano · Rilevata automaticamente",
            @"Turn it on when the call is in English.": @"Attivala quando la call è in inglese.",
            @"Open panel": @"Apri pannello",
            @"Open transcript": @"Apri trascrizione",
            @"Open recap": @"Apri riassunto",
            @"Open translation": @"Apri traduzione",
            @"Open the full recap →": @"Apri il riassunto completo →",
            @"Go to section": @"Vai alla sezione",
            @"Last call": @"Ultima call",
            @"Last call · %@": @"Ultima call · %@",
            @"Today · %@ · %@ participants": @"Oggi · %@ · %@ partecipanti",
            @"%@ · %@ · %@ participants": @"%@ · %@ · %@ partecipanti",
            @"The summary arrives at the end of the call.": @"Il riassunto arriverà a fine call.",
            @"Disable or change the provider in settings.": @"Disattiva o cambia provider nelle impostazioni.",
            @"The full history lives in the Calls section.": @"Lo storico completo vive nella sezione Call.",
            @"Pause": @"Pausa",
            @"Stop": @"Termina",
            @"English → Italian · Apple Translation": @"Inglese → Italiano · Apple Translation",
            @"%d turns · %d sentences": @"%d turni · %d frasi",
            @"%d file": @"%d file",
            @"%d files": @"%d file",
            @"Latest phrase": @"Ultima frase",
            /* Calls */
            @"Search calls": @"Cerca nelle call",
            @"Today": @"Oggi",
            @"Yesterday": @"Ieri",
            @"This week": @"Questa settimana",
            @"No call matches this search.": @"Nessuna call corrisponde alla ricerca.",
            @"Microphone and system audio are missing.": @"Mancano il microfono e l’audio di sistema.",
            @"Microphone is missing. Without it Ascolto cannot transcribe your voice.": @"Manca il microfono. Senza di esso Ascolto non può trascrivere la tua voce.",
            @"1 permission missing": @"1 permesso mancante",
            @"%ld permissions missing": @"%ld permessi mancanti",
            @"‹ Calls": @"‹ Call",
            @"Search by title, date or participant": @"Cerca per titolo, data o partecipante",
            @"Newest calls first. Search filters title, date and participants.": @"Le call più recenti in alto. La ricerca filtra titolo, data e partecipanti.",
            @"All calls": @"Tutte le call",
            @"Recap": @"Riassunto",
            @"Participants": @"Partecipanti",
            @"Unknown call": @"Call senza titolo",
            /* Call detail */
            @"Transcript": @"Trascrizione",
            @"Activity": @"Attività",
            @"Summary": @"Sintesi",
            @"Decisions": @"Decisioni",
            @"Actions": @"Azioni",
            @"Open questions": @"Punti aperti",
            @"Risks and concerns": @"Rischi",
            @"Numbers, dates and names to verify": @"Numeri, date e nomi da verificare",
            @"Details": @"Dettagli",
            @"Transcription model": @"Modello di trascrizione",
            @"Files": @"File",
            @"You": @"Tu",
            @"Speaker %@": @"Parlante %@",
            @"Show in Finder": @"Mostra nel Finder",
            @"Regenerate summary": @"Rigenera riassunto",
            @"Generating the summary…": @"Generazione del riassunto in corso…",
            @"The summary was updated.": @"Riassunto aggiornato.",
            @"No summary for this call yet.": @"Nessun riassunto per questa call.",
            @"Select an AI provider and model in Settings to generate summaries.": @"Scegli un provider AI e un modello nelle impostazioni per generare i riassunti.",
            @"AI summaries are unavailable in this build.": @"I riassunti AI non sono disponibili in questa build.",
            @"What happened to this call": @"Cosa è successo a questa call",
            @"Copy diagnostics": @"Copia diagnostica",
            @"Diagnostics copied. No audio or call text.": @"Diagnostica copiata. Nessun audio né testo della call.",
            @"Diagnostics contain no audio or call text.": @"La diagnostica non contiene audio né testo della call.",
            @"Recording completed": @"Completata",
            @"Recording failed": @"Non riuscita",
            @"Transcription completed": @"Completata",
            @"Live translation completed": @"Completata",
            @"Summary completed": @"Completato",
            @"No saved files": @"Nessun file salvato",
            @"No transcript for this call yet.": @"Nessuna trascrizione per questa call.",
            @"Not generated": @"Non generato",
            @"Unavailable": @"Non disponibile",
            @"during the call": @"durante la call",
            /* Onboarding */
            @"Welcome": @"Benvenuto",
            @"Ascolto listens to your calls.\nIt does not send them anywhere.": @"Ascolto ascolta le tue call.\nNon le manda a nessuno.",
            @"It transcribes on the Mac, separates your voice from the others and, if you want, translates what you hear into Italian.": @"Trascrive sul Mac, separa la tua voce da quella degli altri e, se vuoi, traduce in italiano quello che senti.",
            @"Audio stays on the Mac. If you enable AI recaps, only the transcript text is sent to the provider you choose.": @"L’audio resta sul Mac. Se attivi i riassunti AI, solo il testo trascritto viene inviato al provider che scegli.",
            @"Start": @"Inizia",
            @"I will do it later": @"Lo faccio dopo",
            @"Give Ascolto what it needs": @"Dai ad Ascolto ciò che gli serve",
            @"You can change everything later in settings.": @"Puoi cambiare tutto dopo nelle impostazioni.",
            @"REQUIRED": @"NECESSARI",
            @"OPTIONAL": @"OPZIONALI",
            @"To transcribe your voice.": @"Per trascrivere la tua voce.",
            @"To hear the other participants and translate them. Requires “Screen & System Audio Recording”.": @"Per sentire gli altri partecipanti e tradurli. Richiede “Registrazione schermo e audio di sistema”.",
            @"To recognise the call window.": @"Per riconoscere la finestra della call.",
            @"To add title and participants to the transcript.": @"Per aggiungere titolo e partecipanti alla trascrizione.",
            @"Allow": @"Consenti",
            @"Back": @"Indietro",
            @"Without system audio you will only hear your own voice.": @"Senza audio di sistema sentirai solo la tua voce.",
            @"Skip optional": @"Salta gli opzionali",
            @"Continue": @"Continua",
            @"Choose how to listen": @"Scegli come ascoltare",
            @"Transcription stays on the Mac. Live translation is optional.": @"La trascrizione resta sul Mac. La traduzione live è opzionale.",
            @"On-device transcription": @"Trascrizione sul Mac",
            @"Whistle · included, already selected. Change the model in settings.": @"Whistle · incluso, già selezionato. Cambia modello dalle impostazioni.",
            @"Translate what the others say into Italian while you talk.": @"Traduci in italiano quello che dicono gli altri, mentre parli.",
            @"FROM": @"DA",
            @"TO": @"A",
            @"Detected automatically": @"Rilevata automaticamente",
            @"You can force a language from the live panel.": @"Puoi forzare una lingua dal pannello live.",
            @"If a language is missing we show a warning and the original: no downloads during the call.": @"Se una lingua manca, mostriamo un avviso e l’originale: nessun download durante la call.",
            @"Only sentence text is translated. Audio never leaves the Mac.": @"Solo il testo delle frasi viene tradotto. L’audio non lascia il Mac.",
            @"Do you want call recaps?": @"Vuoi i riassunti delle call?",
            @"After each call Ascolto can prepare decisions, actions and open points.": @"Dopo ogni call, Ascolto può preparare decisioni, azioni e punti aperti.",
            @"OPTIONAL STEP": @"OPZIONALE",
            @"Sign in with ChatGPT": @"Accedi con ChatGPT",
            @"Use your ChatGPT plan for recaps.": @"Usa il tuo piano ChatGPT per i riassunti.",
            @"Use OpenRouter": @"Usa OpenRouter",
            @"Have an API key? Connect your account.": @"Hai una API key? Collega il tuo account.",
            @"Other providers": @"Altri provider",
            @"OpenCode and the other providers live in settings.": @"OpenCode e gli altri provider sono nelle impostazioni.",
            @"Configure later": @"Configura più tardi",
            @"Connected, almost ready": @"Connesso, quasi pronto",
            @"Choose the model and decide whether recaps run automatically.": @"Scegli il modello e decidi se creare i riassunti automaticamente.",
            @"ChatGPT connected": @"ChatGPT connesso",
            @"Account: %@": @"Account: %@",
            @"MODEL": @"MODELLO",
            @"Choose a text model": @"Scegli un modello di testo",
            @"Create recaps automatically after each call": @"Crea i riassunti automaticamente dopo ogni call",
            @"Only the transcript text is sent to the provider. Audio stays on the Mac.": @"Solo il testo trascritto viene inviato al provider. L’audio resta sul Mac.",
            @"All set": @"Tutto pronto",
            @"Start listening": @"Inizia ad ascoltare",
            @"Open the menu bar": @"Apri il menu bar",
            @"You can change the folder in settings.": @"Puoi cambiare cartella dalle impostazioni.",
            @"No recording starts without a call or a manual start.": @"Nessuna registrazione parte senza una call o un avvio manuale.",
            @"Ascolto starts by itself when it detects a call. You can always start it by hand from the menu bar.": @"Ascolto parte da solo quando rileva una call. Puoi sempre avviarlo a mano dal menu bar.",
            @"Finish": @"Fine",
            /* Live panel */
            @"Listening · %@": @"In ascolto · %@",
            @"Saving…": @"Salvataggio…",
            @"Original only": @"Solo originale",
            @"Auto": @"Auto",
            @"German": @"Tedesco",
            @"French": @"Francese",
            @"Spanish": @"Spagnolo",
            @"Dutch": @"Olandese",
            @"Polish": @"Polacco",
            @"Waiting for someone to speak": @"In attesa che qualcuno parli",
            @"The translation appears here, phrase by phrase.": @"La traduzione compare qui, frase per frase.",
            @"Back to live": @"Torna al live",
            @"Excluded from screen sharing when possible": @"Escluso dalla condivisione quando possibile",
            @"Click to confirm": @"Clic per confermare",
            @"End?": @"Termina?",
            @"Close": @"Chiudi",
            @"Open live translation settings": @"Apri le impostazioni della traduzione live",
            @"Waiting": @"In attesa",
            @"The call started, but nobody has spoken yet.": @"La call è iniziata, ma nessuno ha ancora parlato.",
            @"Language not installed": @"Lingua non installata",
            @"Open System Settings to add the language pack.": @"Apri Impostazioni di Sistema per aggiungere il pacchetto lingua.",
            @"Translation unavailable": @"Traduzione non disponibile",
            @"The original stays visible; live keeps working.": @"L’originale resta visibile; il live continua a funzionare.",
            @"Not shared": @"Non condiviso",
            @"Whole call · %d turns": @"Tutta la call · %d turni",
            @"SPEAKER %d": @"SPEAKER %d",
            @"Others": @"Altri",
            @"Waiting for a call…": @"In attesa di una call…",
            @"Translation engine unavailable": @"Motore di traduzione non disponibile",
            /* Menu */
            @"Open Ascolto": @"Apri Ascolto",
            @"Ready for a call": @"Pronto per una call",
            @"Automatic monitoring is on": @"Il monitoraggio automatico è attivo",
            @"Start transcription": @"Avvia trascrizione",
            @"Stop transcription": @"Termina trascrizione",
            @"Settings…": @"Impostazioni…",
            @"Quit Ascolto": @"Esci",
            @"Live translation active": @"Traduzione live attiva",
            @"Show translation panel": @"Mostra pannello traduzione",
            /* Settings additions */
            @"Language of the interface": @"Lingua dell’interfaccia",
            @"Italian and English. Follows the system language.": @"Italiano e inglese. Segue la lingua di sistema.",
            @"Italian": @"Italiano",
            @"English": @"Inglese",
            @"Follow the system language": @"Segui la lingua di sistema",
            @"Changes apply immediately": @"Le modifiche sono immediate",
            /* Permissions and states */
            @"Not determined": @"Non richiesto",
            @"Denied": @"Negato",
            @"Restricted": @"Limitato",
            @"Screen sharing": @"Condivisione schermo",
            @"Hide while sharing": @"Nascondi durante la condivisione",
            @"Text size": @"Dimensione del testo",
            @"Search": @"Cerca",
            @"Close search": @"Chiudi ricerca",
            @"Previous result": @"Risultato precedente",
            @"Next result": @"Risultato successivo",
            @"No results": @"Nessun risultato",
            @"%lu of %lu": @"%lu di %lu",
            @"Small": @"Piccolo",
            @"Medium": @"Medio",
            @"Large": @"Grande",
            @"Panel": @"Pannello",
            @"Stay open after stop": @"Resta aperto dopo lo stop",
            @"Shortcut": @"Scorciatoia",
            @"The panel does not steal focus from the call.": @"Il pannello non ruba il focus alla call.",
            @"Engine": @"Motore",
            @"On device · macOS 26 · no text to the cloud": @"Sul dispositivo · macOS 26 · nessun testo al cloud",
            @"Target language": @"Lingua di destinazione",
            @"Source languages": @"Lingue sorgente",
            @"Auto-detect picks the model for each turn.": @"L’auto-detect sceglie il modello per ogni turno.",
            @"Missing languages do not block the original. No downloads during the call.": @"Le lingue mancanti non bloccano l’originale. Nessun download durante la call.",
            @"On earlier macOS": @"Su macOS precedenti",
            @"Download model": @"Scarica modello",
            @"Next call": @"Prossima call",
            @"Always on top": @"Sempre in primo piano",
        };
    });
    return table;
}

NSString* AscoltoSystemLanguage(void) {
    NSString* preferred = NSLocale.preferredLanguages.firstObject ?: @"en";
    return [preferred.lowercaseString hasPrefix:@"it"] ? @"it" : @"en";
}

NSString* AscoltoUILanguage(void) {
    /* Preview and regression suites pin the copy instead of inheriting the host. */
    const char* override = getenv("ASCOLTO_UI_LANGUAGE");
    if (override && *override) return [@(override) hasPrefix:@"it"] ? @"it" : @"en";
    if (gLanguage.length) return gLanguage;
    return AscoltoSystemLanguage();
}

void AscoltoSetUILanguage(NSString* code) {
    gLanguage = [code.lowercaseString hasPrefix:@"it"] ? @"it" :
                [code.lowercaseString hasPrefix:@"en"] ? @"en" : nil;
}

BOOL AscoltoFollowsSystemLanguage(void) { return [gPreference isEqual:@"system"]; }

void AscoltoSetFollowSystemLanguage(BOOL follow) {
    if (follow) gPreference = @"system";
    else gPreference = AscoltoUILanguage();
}

NSString* AscoltoUILanguagePreference(void) { return gPreference ?: @"system"; }

void AscoltoSetUILanguagePreference(NSString* preference) {
    NSString* value = preference.lowercaseString;
    if ([value isEqual:@"it"] || [value isEqual:@"en"]) {
        gPreference = value;
        gLanguage = value;
    } else {
        gPreference = @"system";
        gLanguage = nil;
    }
}

NSString* AscoltoText(NSString* english) {
    if (!english.length) return @"";
    if ([AscoltoUILanguage() isEqual:@"it"]) {
        NSString* translated = Italian()[english];
        if (translated) return translated;
    }
    return english;
}

NSString* AscoltoLanguageName(NSString* code) {
    NSString* value = [code stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].lowercaseString;
    if (value.length > 2) value = [value substringToIndex:2];
    if ([value isEqual:@"en"]) return AscoltoText(@"English");
    if ([value isEqual:@"it"]) return AscoltoText(@"Italian");
    if ([value isEqual:@"de"]) return AscoltoText(@"German");
    if ([value isEqual:@"fr"]) return AscoltoText(@"French");
    if ([value isEqual:@"es"]) return AscoltoText(@"Spanish");
    if ([value isEqual:@"nl"]) return AscoltoText(@"Dutch");
    if ([value isEqual:@"pl"]) return AscoltoText(@"Polish");
    if (!value.length || [value isEqual:@"au"] || [value isEqual:@"auto"]) return AscoltoText(@"Auto");
    return value.uppercaseString;
}
