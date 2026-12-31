# Quizabend

Quiz-App für Familien- und Freundesabende. Der Spielleiter sammelt Ideen, legt Kategorien und Fragen an, zeigt sie im Vollbild und vergibt Punkte. Mitspieler scannen einen QR-Code, geben ihren Namen ein und tippen ihre Antworten auf dem Handy, ohne Konto. Die Antworten werden automatisch geprüft, der Spielleiter kann jede Wertung ändern. Über einen eigenen QR-Code wird sein Handy zur Fernbedienung für die Präsentation.

Über den Umschalter „Spiele“ lässt sich eine Kniffelpartie starten: Gewürfelt wird am Tisch, jeder führt seinen Block auf dem Handy, die App rechnet und zeigt alle Blöcke auf dem großen Bildschirm.

Ebenso Wizard: Gespielt wird mit den echten Karten, Ansagen und Stiche kommen vom Handy. Die Datenbank achtet auf die Reihenfolge der Ansagen und darauf, ob die letzte Zahl erlaubt ist, und kennt Bombe und Wolke.

Und Phase 10: Auch hier liegen die echten Karten auf dem Tisch. Am Ende jeder Runde tippt jeder auf dem Handy ein, ob die Phase geschafft ist und welche Karten übrig sind. Die App zählt die Punkte, weiß, wer welche Phase als Nächstes braucht, und erkennt das Ende samt Stechen.

Und Skyjo Action: Wer alle Karten offen hat, meldet das auf dem Handy. Danach tippt jeder die übrigen Karten oder gleich die Summe ein. Die App verdoppelt die Punkte, wenn der Beender nicht allein die wenigsten hat, und beendet die Partie, sobald jemand 100 Punkte erreicht.

Und Elfer raus!: Die Rundenzahl legt der Spielleiter vorher fest oder lässt sie offen. Wer alle Karten los ist, meldet das auf dem Handy und bekommt 0 Punkte. Alle anderen tippen ihre restlichen Handkarten oder gleich die Summe ein. Am Ende gewinnt, wer die wenigsten Minuspunkte hat.

Und Doppelkopf, zu viert bis zu sechst: Nach jedem Spiel trägt einer für alle ein, wer Re war, die Augen, Ansagen und Sonderpunkte. Die App rechnet nach den Turnierregeln des Deutschen Doppelkopf-Verbands ab, auch Soli. Verdoppeln, Karlchen fangen, Bockrunden und Geld lassen sich vor dem Start einschalten.

Und Stadt, Land, Fluss: Der Spielleiter wählt die Kategorien, die App zieht einen Buchstaben, der noch nicht dran war. Alle schreiben auf dem Handy, bis jemand stoppt. Danach stehen alle Antworten auf dem großen Bildschirm. Die App vergibt 20, 10, 5 oder 0 Punkte, die sich ändern lassen. 20 gibt es nur, wenn sonst niemand in der Kategorie Punkte hat.

Und 6 nimmt!: Nach jeder Runde tippt jeder auf dem Handy die genommenen Karten oder gleich die Summe der Hornochsen ein. Schluss ist, sobald jemand mehr als 66 hat, dann gewinnt, wer die wenigsten hat.

Die Seite besteht nur aus statischen Dateien und läuft über GitHub Pages. Quizze, Antworten und Bilder liegen in einem Supabase-Projekt, nicht in diesem Repository.

| Datei | Inhalt |
| --- | --- |
| `index.html` | Oberfläche und Spiellogik |
| `cloud.js` | Verbindung zu Supabase: Anmeldung, Datenbank, Bilder, Live-Verbindung |
| `config.js` | Adresse und öffentlicher Schlüssel des Supabase-Projekts |
| `supabase/schema.sql` | Tabellen, Zugriffsregeln und Bildspeicher |
| `lib/` | Mitgelieferte Bibliotheken |

## Einrichten

1. Supabase-Projekt anlegen und `supabase/schema.sql` im SQL-Editor ausführen. Das Skript darf mehrfach laufen.
2. In `config.js` die Projekt-URL und den öffentlichen Schlüssel (publishable key) eintragen, niemals den geheimen Schlüssel.
3. In Supabase unter Authentication, URL Configuration die Adresse der Webseite als Site URL eintragen.
4. Seite öffnen und „Konto anlegen“ wählen. Das erste Konto wird Spielleiter, weitere Konten bekommen keinen Zugriff.
5. In Supabase neue Registrierungen abschalten.

## Wer darf was

Nur der Spielleiter liest und schreibt die Tabellen. Handys können ausschließlich die bereits gezeigten Fragen abrufen (`get_live`), die Lösungen erst nach der Auflösung, sich mit einem Namen anmelden, solange der Spielleiter das erlaubt (`join_quiz`), und Antworten abgeben (`submit_answers`). Bei einer Kniffelpartie lesen sie die Blöcke aller Mitspieler (`get_game`), melden sich an (`join_game`) und schreiben nur in den eigenen Block (`enter_game`), bei Wizard nur eigene Ansagen und Stiche sowie die Bombe (`wizard_move`), bei Phase 10 nur die eigenen Restkarten (`phase10_move`), bei Skyjo Action nur die eigenen Punkte und wer die Runde beendet hat (`skyjo_move`), bei Elfer raus! nur die eigenen Minuspunkte und wer alle Karten los ist (`elfer_move`), bei Doppelkopf das Ergebnis des laufenden Spiels für alle (`doko_move`), bei Stadt, Land, Fluss nur eigene Wörter, eigene Punkte und den Stopp (`slf_move`), bei 6 nimmt! nur die eigenen Hornochsen (`nimmt_move`). Die Wörter der anderen bekommen sie erst nach dem Stopp. Bilder sind für alle lesbar, die ihre zufällige Adresse kennen.

## Gut zu wissen

Kostenlose Supabase-Projekte pausieren nach etwa einer Woche mit wenig Nutzung. Dagegen ruft `.github/workflows/wachhalten.yml` die Datenbank zweimal am Tag kurz auf. Schlägt der Aufruf fehl, schickt GitHub eine Mail. Automatische Sicherungen gibt es im kostenlosen Tarif nicht. Vor dem Quizabend also kurz prüfen, ob die App lädt, und ab und zu auf der Startseite „Sicherung herunterladen“ antippen.
