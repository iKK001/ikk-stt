# Changelog

What changed from build to build, newest first. Every build is version
0.0.1; the number in brackets is the build number shown in the app.

This is a summary. The commit history of this repository begins with
build 86; the builds before it are listed here by their dates.

## 2026-12-04

- **(102)** Two parts of the profile page added in builds 99 and 100 no
  longer change the accessibility tree while the app runs (the tap
  beside the controls that takes back a teach selection, and the
  changing lines of the notes), after the console showed "Failed to
  update ui::AXTree" again.
- **(101)** Fixed: every take of "Add and train" (saying a word five
  times) left its microphone stream running until the app was closed.
  The microphone stayed open, the app kept working on sound nobody
  used, and the log filled with "audio consumer too slow, dropping
  frames". A microphone stream now always ends when it is let go.
  Spoken signs can be edited: General > "Spoken signs" opens a page
  where, for each dictation language, the built-in words (Punkt, Komma,
  Neue Zeile ...) can be switched off one by one and own words added (a
  new word for a sign, another sign for a built-in word, a new line or
  a new paragraph). Own words also work in a language that has no
  built-in ones. Each dictation language has its own list; the lists
  apply in all profiles, and a change applies from the next start of
  the dictation.
  English, French and Italian have built-in spoken signs of their own,
  in the words dictation programs use ("comma", "virgule", "virgola",
  "new line", "à la ligne", "a capo" ...), and French and Italian words
  for the quotation marks; French sets its narrow space before ? ! : ;.
  The German words no longer stand in for other languages.
- **(100)** A switch for the quotation commands, with the language (next
  to the gender colon): on, "Zitat" and "Zitat Ende" (English: "quote"
  and "end quote") set the quotation marks of the language as before;
  off, the words are written as words. The other spoken signs are not
  affected.
  Messages are no longer shown in red. They are collected as "Notes" in
  the status card: a list that opens, with the time of each note, a
  button that copies the notes together with the settings (no API key,
  no dictated text) for the makers, and one that empties the list.
  Nothing is written to a file.
- **(99)** One vocabulary. The personal vocabulary (so far a field with
  the language) and the training (so far a card of its own) are one card
  "Vocabulary" above the ventilator card, with one list of words and two
  switches. "Send as word proposals": the words go to the speech service
  as words to expect (the first 100 with every request). "Replace what
  was misheard": for a word that was also said five times, what the
  service hears for it is written as the word; the switch can be turned
  on once a word is trained, in a personal profile with impaired speech
  (the card says what is missing). Two buttons: "Add" (one or several
  words) and "Add and train" (the word is said five times). The
  vocabulary entered before joins the list by itself.
  The page of the vocabulary is denser, sorted, and has a search field;
  an icon in each row shows whether the word has heard forms and says
  it five times when tapped.
  The speech tricks (agreed words, re-check, quick text) show only with
  impaired speech; with clear speech they and the replacing are not
  used.
  Each heard form of a trained word is stored with the speech service
  that returned it and is used only with that service; forms from before
  are used with every service. The page of the vocabulary has chips for
  the services with forms.
  Speaking on a ventilator: a word of the vocabulary that a breath
  broke into parts is put together again, like a dictionary word (names
  and terms are in no dictionary).
  "Teach from the last text": a selection can be taken back with Cancel,
  with a tap beside the controls, or by tapping the one selected word
  again.
- **(98)** An exported profile file is named `<name>_profile.json`, with
  the spaces of the name as underscores (`Anna_Muster_profile.json`).
- **(97)** Zitat / Zitat Ende (and the other quotation commands): where
  the speech service has already set a quotation mark at that place, the
  command adds none, so no mark stands twice.
- **(96)** Profiles as files. "Export profile" in a profile's header saves
  the profile (Default or personal) as a JSON file: name, icon, colour
  and every setting of the profile, trained words included. No API key is
  in the file, and not the recorded start and stop commands. The plus
  button now asks: create with the wizard, or import a profile from a
  file; a profile file dropped on the window is imported too. An imported
  profile is always a new personal profile and becomes the active one; a
  file that is not a profile file changes nothing.
- **(95)** On-device corrector: a word (or up to three) picked for
  correction with the correction button is spelled boldly: capitalised
  words are respelled too, and the dictionary word may be two letters
  away ("Probleeem" becomes "Problem"), when one dictionary word is
  clearly the nearest. Running text and longer ranges stay as careful as
  before, so that names are left alone.
- **(94)** The spoken stop ("Geh schlafen", "Mikrofon ausschalten",
  "Diktat stopp", "stop dictation") ends the dictation only in a profile
  with the start and stop commands switched on, where the start word
  brings it back. Without them the words are typed as text.

## 2026-12-03

- **(93)** Click to click and click to end ask the program in front to
  select the range itself (UI Automation), without mouse or keys; the
  drag and the key press remain for programs that cannot. Word did not
  select on the drag. The log says which way was taken.
- **(92)** Dictation goes on after a correction or a click inside the
  text: the check of typed text looks for it anywhere in the field, not
  only at its end (it took words typed inside the text for typing that
  had failed, and typed nothing more). The log says when typing into the
  program stops and why.
- **(91)** The `package` workflow keeps the compiled dependencies and the
  Flutter SDK from run to run.
- **(90)** The app builds with the compiler of Visual Studio 2026 (a
  plugin's use of an outdated header stopped the build there).
- **(89)** README: a note on what the installer on the releases page
  contains.
- **(88)** The workflow that packs the Windows zip is called `package`:
  run by hand, it attaches the zip and its SHA-256 to the run.
- **(87)** This changelog.
- **(86)** The capture chain can take further processing stages from the
  program that links them; their values travel through the settings
  untouched. A profile's sound section holds automatic gain and preamp
  gain. The command-line tool takes `--stage key=value`.

## 2026-11-22

- **(85)** Click to click selects in one jump instead of a pointer moved in
  steps. The letters in front of a correction range are no longer read
  with the keyboard (it flickered, cost up to a second and a half and
  could leave letters selected); the capital letter follows the replaced
  text. The log names the range, the keys held and the clicked points at
  each press of the start button.
- **(84)** Voice correction listens before it selects: the microphone opens
  right after the click, so words spoken at once are not lost. Click to
  click selects by a mouse drag instead of a click and a Shift-click
  (Sticky Keys held a lone Shift on). The copy of the selected range is
  waited for longer and asked for a second time when the program in front
  does not answer. With `IKK_LOG_FILE` set to a file path the log lines go
  into that file.
- **(83)** Correction clicks wait until the mouse button is up again;
  clicks beside the drawn buttons count; a word is selected by a
  double-click of its own when the user's click is too old; swapped mouse
  buttons are respected. The help line under the buttons goes away while
  the mouse is on it.
- **(82)** Selecting with the keyboard works whatever Num Lock says, so
  correction ranges stay selected (one word, click to click, cursor to
  end).
- **(80)** The app is called Bettina: in the app, window title, Task
  Manager, Start menu, Installed apps, README and release title.
  Repository, `ikk-stt.exe` and install folder keep their names.
- **(79)** Stored API keys survive a renamed program file: the key store's
  name is fixed in the build, and key files of the earlier name are moved
  over at start.
- **(78)** The floating buttons grow from the button the mouse comes to
  first. Closing the window quits the app by default; keeping it running
  is a saved choice. Delete profile also at the bottom of a profile's
  page. The install script lists the app under Installed apps with an
  Uninstall.
- **(77)** The program file is called `ikk-stt.exe`; install and uninstall
  scripts, release build and README follow.
- **(76)** Install with one PowerShell line: a release build packs the app
  as a zip with its SHA-256 and publishes it as a GitHub release;
  `install.ps1` downloads, checks and unpacks it for the current user,
  running it again updates, `uninstall.ps1` removes it.
- **(75)** Word suggestions: press the start button, click once on a word,
  and five other things that may have been said appear as a list under
  that word, asked from the profile's AI corrector (OpenAI or Anthropic).
  The text around the word is read from the program itself and sent
  along; a click on a suggestion replaces the word. New range symbol; the
  settings for closing the window and for starting with the computer are
  explained anew.

## 2026-11-21

- **(74)** Speaking on a ventilator: a profile setting with the longest
  breathing pause (1–8 s), shortening of breathing pauses and joining of
  word parts. With it on, no pause up to a breath ends or cuts anything,
  also not inside a word; recordings go in pieces instead of a live
  stream; word parts written apart are joined when the whole is a
  dictionary word (German, English, French, Italian). First values, not
  yet measured on ventilator speech.
- **(73)** Recording the start and the stop command: the prompt to speak
  appears only once the microphone listens, nothing repeats by itself,
  each command can be recorded anew on its own. Trained words have a page
  of their own per profile with a play and a delete button. A copy button
  puts the app, system and profile details and the full settings on the
  clipboard.
- **(72)** Recording the start and the stop command gets through: wider
  limit for three takes, more room with each repeat. The profile shows
  both commands with the words the speech service hears in them, the
  number and length of the recordings and the day they were made. An x in
  every text field empties it.
- **(71)** Live correction reads what stands in front of the range and
  starts with a capital only at a sentence start, for the AI answer and
  for audio replacement; the range keeps its own spaces. Start and stop
  words: short words down to 0.15 s are accepted, and the recording dialog
  names the real reason in the app language.
- **(70)** Floating buttons: the size setting (50–250 %) is the size with
  the mouse away, the growth (0–200 %) is added under the mouse; only the
  drawn buttons count as under the mouse. A help line under the buttons
  says what to click or when to speak. Click to end waits for a click and
  replaces from there to the end. A fifth range, word suggestions, as a
  first stage. History removed and its stored texts deleted. Privacy
  policy with terms of use and disclaimer; licences on one page.
- **(69)** Correction button split in two: the upper button moves on to
  the next range, the lower button starts the correction and shows
  waiting, armed and busy. F8 and F9 removed; no key is taken from other
  programs any more. Button position remembered by the distance to the
  nearest screen edge or by the share of the screen, with an info popup.
  Button size and growth adjustable. About is called Impressum and lists
  all providers. Spoken signs join without stray spaces; gender colon for
  German plurals only.

## 2026-11-20

- **(68)** F8 moves the correction button's range on and F9 flips the
  AI/Audio switch, also while another program is in front; the new range
  is saved and shown on the wand.
- **(66, 67)** F2 for the next correction range and F3 for the AI/Audio
  switch; capture-timeout and consent fixes.

## 2026-11-15

- **(65)** Audio replacement keeps every spoken word: it closes only after
  the reading that covers the end of the speech, and a replacement
  session sends the whole short thought as one clip.
- **(64)** Agreed-words mode types short thoughts again: a command, a
  single word or a short sentence that comes as one reading goes out as
  read; longer thoughts keep the voting.
- **(63)** Panel drawn with GDI+ into a layered window: smooth edges, no
  flicker. No colour mark on the selection any more; the arc on the wand
  is the only progress sign.
- **(62)** Busy arc as a brand-blue band inside the ring while listening,
  red while processing.
- **(61)** Single word: the user's click counts as the first half of the
  double-click, so the word, not the line, is selected.
- **(60)** Audio correction: the floating panel carries microphone, wand
  and an AI/Audio switch; the wand corrects the range by AI or replaces it
  by what is said, in four ranges (click to click, click to end, single
  word, whole text). The Default profile is pinned to the plain setup;
  every speech trick is a choice of a personal profile. On-device
  corrector offered first and used without a key.
- **(59)** On-device corrector (grammar rules and spelling for German and
  English, no account), used whenever the chosen corrector has no key.
  Floating buttons change size and colour smoothly.
- **(58)** User profiles with a wizard, a General page and History.
  Background mode: tray icon, window closes to the tray, start with
  Windows. Correction button next to the microphone with LanguageTool,
  OpenAI and Anthropic correctors and a range setting. Voice start and
  stop as commands; a spoken stop finishes the sentence instead of
  deleting it. New app icon.
- **(56)** Impaired voice: the span of the agreement window as a setting
  (8 s default); a usage line with audio sent against audio recorded, in
  the app and the command-line tool.
- **(55)** Settings texts in all ten app languages: cards, toasts,
  dialogs, status lines and summary follow the chosen app language.

## 2026-11-01

- **(54)** Voice commands for text navigation in German (`Cmd.md`), sent
  as key chords; app language with localised messages.
- **(53)** Settings page by mode: the cards for the impaired voice slide
  in under the switch, Advanced folds for fine-tuning.
- **(52)** Impaired voice: agreed words by time, ending check, latency
  safeguards, training mode with learned words and a German word list,
  suggestion-only live correction, master switch.

## 2026-10-31

- **(51)** Live correction: grammar and spelling checked by LanguageTool
  with the user's own account (consent asked, no anonymous use), applied
  in place with minimal keystrokes. Batch chunks are cut only at gaps
  between words, never inside a word.

## 2026-10-30

- **(50)** ElevenLabs back to 16 kHz uploads (48 kHz tripled the data per
  chunk and delayed results on slow lines).
- **(48, 49)** Dictation summary line only when something happened, then
  moved to debug level; the console stays quiet in normal use.
- **(47)** Batch chunks every 2 s again; automatic gain on by default
  (−16 dBFS, switch in Sound); filtered downsampling 48→16 kHz; Scribe v2
  as ElevenLabs default, Schweizerdeutsch via the German model; the stop
  word listener works at any session rate.
- **(44–46)** The typing flow no longer stalls while speaking; batch
  chunks type in rhythm instead of being pasted; provider refusals and a
  dictation summary in the log.
- **(43)** Batch mode: numbered chunks sent as they arise, sent in
  parallel as the backlog asks with a learnt limit, released in order,
  retries per chunk, cuts at quiet moments. Typing rhythm: human-like
  varying pauses that shrink when text piles up.

## 2026-10-25

- **(42)** Voice commands stored encrypted (AES-256-GCM, key in the secure
  store, file in `%LOCALAPPDATA%`); the old plain file is migrated and
  removed.
- **(41)** The start word keeps working after a provider or language
  change: the microphone stays open, only the start settings change.
- **(40)** Microsoft Azure live keeps dictating after a pause; a
  connection closed by Azure ends the dictation visibly.
- **(38, 39)** Settings: preamp gain and pause as − / + buttons instead of
  sliders (a slider flooded the log with accessibility-tree errors).
- **(37)** No dictation and no listening while the voice commands are
  recorded.
- **(36)** Microsoft Azure: own region field (default `switzerlandnorth`),
  clear error when the region is missing.
- **(35)** Voice commands: the start word is heard the way it was recorded
  (without automatic gain and preamp), fewer needless re-takes; the button
  goes straight between waiting and dictating.
- **(34)** Recording of the start and the stop command improved.
- **(33)** Buffer overruns no longer reopen the microphone; larger frame
  buffer while a provider starts up.
- **(31, 32)** Microsoft Azure provider; the Windows recogniser back for
  tests behind `IKK_WINDOWS_SPEECH=1`, with a log of the installed speech
  languages.
- **(28–30)** Diagnostics: the command-line tool shows state and logs; the
  Windows recogniser runs on a message-pumping thread with timed setup and
  stop.
- **(27)** CI runs only by hand.
- **(26)** Microphone button colours: red while dictating, brand blue
  while listening for the start word, dark grey when off.
- **(25)** Text is pasted by default, in whole segments, through a private
  clipboard that is restored safely.

## 2026-10-24

- **(24)** Windows typing: test options for pacing, sync and paste;
  read-back after the typing test.
- **(23)** Correct `INPUT` record layout for `SendInput`.
- **(19–22)** Formatting, lints and CI set up; read-only CI token.
- First public version: dictation for people with impaired speech on
  Windows.
