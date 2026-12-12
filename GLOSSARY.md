# Lokale Server

**Projekt**  
Eine Gruppe von Diensten, die zu derselben Entwicklungsumgebung gehören.

**DDEV-Projekt**

Eine von DDEV verwaltete Entwicklungsumgebung mit einer `.ddev/config.yaml` im Projektordner. Die DDEV-Ansicht zeigt die bei DDEV registrierten Projekte unabhängig vom Projektkatalog unter „Local Services“.

**Deployer-Pull**

Überträgt die Datenbank, die Uploads oder beides von einem Quellhost in ein lokales TYPO3-DDEV-Projekt. Die Datenbank lässt sich auch als SQL-Dump ohne Import herunterladen.

**Quellhost**

Ein Eintrag unter `hosts` in der `.hosts.yml` des Projekts. Der ausgewählte Schlüssel bestimmt die Deployer-Umgebung und damit unter anderem den `deploy_path` auf dem Server.

**SSH-Alias**

Der Name, über den SSH den Zielserver für den Deployer-Pull auswählt. Der Provider verwendet dafür den lokalen DDEV-Projektnamen. Die Auswahl eines anderen Quellhosts ändert diesen Alias nicht.

**Dienst**  
Ein einzeln bedienbarer Teil eines Projekts, etwa das Frontend, die API oder eine Datenbank. Ein Dienst kann mehrere Ports haben. Ein gespeicherter Dienst bleibt auch im gestoppten Zustand sichtbar.

**Lauf**

Eine konkrete Ausführung eines Dienstes. Bei einem Neustart beginnt ein neuer Lauf mit eigener Prozessidentität und eigenen Logs für die von der App gestarteten Dienste.
