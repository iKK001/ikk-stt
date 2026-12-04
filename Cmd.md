# Voice commands

Spoken inside dictation, in German, as a phrase on its own. A final that
is exactly one of these is carried out instead of typed. The recogniser's
punctuation does not matter ("Neue Zeile." works), nor does case; numbers
can be said as words or digits. When the agreed-words mode types a command
in two pieces ("Neue" … "Zeile"), the first piece is taken back and the
command carried out.

The phrases follow the Dragon NaturallySpeaking German quick-start guide
(`documentation/001_Dragon_Kurzanleitung`). This list is the one that is
implemented; it will change. Source: `crates/ikk-commands` (phrases),
`crates/ikk-engine/src/commands.rs` (what they do).

**Platforms.** Keys and shortcuts go to the focused application through the
desktop sink: macOS (tested), Windows and Linux (same code, SendInput and
wtype/enigo). On the phones the app inserts text through the host (keyboard
extension, accessibility service), which takes text but no key presses yet:
there, only the commands marked *text* work; the others are reported as
"not carried out". The microphone words are the trained start and stop
words of the offline voice commands; "Geh schlafen" and "Wach auf" are
whatever you trained them as.

**Editing the signs.** The words for the signs (punctuation, new line, new paragraph) are the built-in set of the dictation language. In the app, General > Spoken signs changes them for each dictation language: a built-in word can be switched off (it is then written as a word), given another sign, and own words of up to three words can be added, also for a language without built-in ones. Stored in `app.signs` of the settings, one list for each dictation language, the same in every profile. Built-in sets exist for German and Swiss German (the table below), English, French and Italian (the usual words of dictation programs: comma / virgule / virgola, new line / à la ligne / a capo, and so on; the app lists them).

**Inside a sentence.** The signs (all the punctuation words, Zitat / Zitat
Ende, Neue Zeile, Neuer Absatz, Groß) work anywhere in the flow of
dictation, without a pause before or after them: "Hallo Welt Punkt wie
geht es dir Fragezeichen" becomes "Hallo Welt. Wie geht es dir?", "er sagte
Zitat kommt gut Zitat Ende" becomes "er sagte „kommt gut“". Spacing follows
the sign (none before . , ; : ! ? and closing marks, none after opening
marks, none around Bindestrich and Schrägstrich), and the word after a
sentence end, a new line or "Groß" starts with a capital. Commands that
move the cursor or delete must still stand alone, so a word that happens
to match cannot harm the text.

Where a command needs the dictated text ("Streich das", "Markier Lösung"),
the engine uses what it typed itself in this session. After a move it
cannot follow (a line up, a page down, undo, paste), it no longer knows
where the caret is and refuses those commands until the caret is back at
the end ("Gehe zum Dokumentende") or a new session starts.

| Say | Does | Where |
|---|---|---|
| **Mikrofon** | | |
| Geh schlafen · Mikrofon ausschalten · Diktat stopp | ends the dictation (the trained stop word does the same). Only with the start and stop commands switched on in the profile, so that the start word can bring the dictation back; without them the words are typed as text | all |
| Wach auf | the trained start word, recognised offline while waiting | all |
| **Zeilen** | | |
| Neue Zeile | a line break | all, *text* |
| Neuer Absatz | an empty line | all, *text* |
| Drücke Eingabetaste · Eingabetaste | Enter key | desktop |
| Drücke Tab · Tabulator | Tab key | desktop |
| **Löschen** | | |
| Streich das · Lösch das | deletes the last dictated piece | all, *text* |
| Streich das ‹n› Mal | deletes the last n pieces | all, *text* |
| Lösche die letzten ‹n› Wörter · Lösche das letzte Wort | deletes the last n words | all, *text* |
| Zeile löschen | Home, select to the end of the line, delete | desktop |
| Rückschritt ‹n› · Rückschritt | n backspaces | all, *text* at the end |
| Rückgängig machen · Rückgängig | the application's undo (Cmd/Ctrl+Z) | desktop |
| Schneide das aus · Ausschneiden | cut (Cmd/Ctrl+X) | desktop |
| Kopiere das · Kopieren | copy (Cmd/Ctrl+C) | desktop |
| Füge das ein · Einfügen | paste (Cmd/Ctrl+V) | desktop |
| **Markieren** | | |
| Alles markieren · Markier Dokument | select all (Cmd/Ctrl+A) | desktop |
| Markier das | selects the last dictated piece | desktop |
| Markier ‹Wort oder Wörter› | selects those words in the dictated text (last occurrence) | desktop |
| Markier ‹Anfang› bis ‹Ende› | selects from the first words to the last | desktop |
| Markier die nächsten ‹n› Wörter | selects n words to the right of the caret | desktop |
| Markier vorherigen Absatz | selects to the start of the paragraph | desktop |
| Auswahl aufheben | drops the selection (caret at its end) | desktop |
| **Cursor** | | |
| Cursor vor ‹Text› | caret before those words | desktop |
| Cursor nach ‹Text› · Weiter bei ‹Wort› | caret after those words | desktop |
| Gehe zum Anfang · Zeilenanfang | start of the line | desktop |
| Gehe zum Ende · Zeilenende | end of the line | desktop |
| Gehe zum Dokumentanfang · Dokumentanfang | start of the document | desktop |
| Gehe zum Dokumentende · Dokumentende | end of the document | desktop |
| Gehe ‹n› nach unten / oben · Gehe ‹n› Zeilen nach unten / oben | n lines down or up | desktop |
| Gehe ‹n› Zeichen nach links / rechts | n characters | desktop |
| Gehe ‹n› Wörter nach links / rechts | n words | desktop |
| Drücke Pfeil nach rechts / links / oben / unten | one arrow key | desktop |
| Seite nach oben / unten | Page Up / Page Down | desktop |
| **Formatieren** | | |
| Fett · Mach das fett | bold shortcut (Cmd/Ctrl+B); select first | desktop |
| Kursiv · Mach das kursiv | italic shortcut (Cmd/Ctrl+I) | desktop |
| Unterstreich das · Unterstreichen | underline shortcut (Cmd/Ctrl+U) | desktop |
| Mach das gross | the last dictated piece in capitals | all, *text* |
| Mach das klein | the last dictated piece in lower case | all, *text* |
| Grossschaltung anfangen / beenden | everything dictated from now on in capitals | all, *text* |
| **Korrigieren und Buchstabieren** | | |
| Korrigier das | selects the last dictated piece; the next dictation replaces it | desktop |
| Korrigier ‹Wort oder Wörter› | selects those words; the next dictation replaces them | desktop |
| Schreib das · Buchstabier das | the next thing you say is taken letter by letter | all, *text* |
| Schreib ‹gross b a Bindestrich 5› | types the spelled letters: single letters, the spelling alphabet (Anton, Berta, Cäsar …), digits, "gross" before a capital, Bindestrich, Leerzeichen, Punkt, Komma, Unterstrich, At | all, *text* |
| Starte Buchstabiermodus / Buchstabiermodus beenden | every thought spelled until ended | all, *text* |
| **Satzzeichen** (said on their own) | | |
| Punkt · Komma · Ausrufezeichen · Fragezeichen · Doppelpunkt · Semikolon / Strichpunkt | . , ! ? : ; | all, *text* |
| Apostroph · Klammer auf / zu · Anführungszeichen (unten / oben) · Gedankenstrich · Bindestrich · Unterstrich | ' ( ) „ “ – - _ | all, *text* |
| Groß ‹Wort› · Großbuchstaben ‹Wort› | the next dictated word starts with a capital | all, *text* |
| Wiederherstellen | redo (Cmd+Shift+Z / Ctrl+Y) | desktop |
| Nächstes Wort · Vorheriges Wort | one word right / left | desktop |
| Leerzeichen · Sternchen · Gleichheitszeichen · Auslassungspunkte · Eurozeichen · Dollarzeichen · Gradzeichen · Et-Zeichen · Raute · Smiley · Zwinkerndes Gesicht · eckige / geschweifte Klammer auf / zu · kleiner als · grösser als · senkrechter Strich · Tilde · Rückwärtsschrägstrich | ␠ * = … € $ ° & # :-) ;-) [ ] { } < > \| ~ \\ | all, *text* |
| Anführungszeichen auf / zu · Gänsefüsschen auf / zu | same as Zitat / Zitat Ende | all, *text* |
| Zitat · Zitat Ende | the opening and the closing quotation mark of the dictation language: „ “ German, « » Swiss German, Italian, Spanish, Portuguese, « » with narrow spaces French, „ ” Croatian and Serbian, “ ” otherwise; the word after "Zitat" joins without a space; where the speech service has already set a quotation mark at that place, the command adds none; a switch with the language turns the quotation commands off, and the words are then written as words | all, *text* |
| At / Klammeraffe · Pluszeichen · Und-Zeichen · Paragraphenzeichen · Nummernzeichen · Prozentzeichen · Schrägstrich · Zwinkerndes Gesicht | @ + & § # % / ;-) | all, *text* |

## From the guide, not implemented

Windows, browser, e-mail, mouse and application commands ("Starte Microsoft
Word", "Maus nach oben", "Öffne die Top-Webseite für …"), "Zeige
Diktierfenster an", "Mache die vorherige Zeile fett", bullet lists
("mit/ohne Aufzählungszeichen"), "Zurückgehen", "Zeige mir Hilfe", and the
numbered correction menu ("Nimm 1"): the app has no such menu — mistakes are
taught in the Training card instead.
