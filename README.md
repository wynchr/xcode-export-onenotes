# Export OneNote → Markdown

App macOS (SwiftUI) qui exporte des carnets OneNote d'un compte Microsoft 365 pro ou école en fichiers Markdown, en gardant les noms et l'arborescence : carnet › groupes de sections › section › pages et sous-pages.

OneNote pour Mac n'a ni AppleScript ni export Markdown, et son cache local est dans un format propriétaire. L'app lit donc les carnets en ligne, en **lecture seule** (autorisation `Notes.Read.All`), via l'API Microsoft Graph.

## 1. Enregistrer l'app dans Microsoft Entra (une seule fois)

Votre organisation doit autoriser les utilisateurs à enregistrer des applications. Si ce n'est pas le cas, demandez ces étapes à votre service informatique.

1. Ouvrez <https://entra.microsoft.com>, puis **Applications › Inscriptions d'applications › Nouvelle inscription**.
   - Nom : `Export OneNote`
   - Types de comptes : **Comptes dans cet annuaire d'organisation uniquement**
   - URI de redirection : laisser vide, puis **Inscrire**.
2. Dans **Authentification**, cliquez sur **Ajouter une plateforme**, choisissez **iOS / macOS**, puis entrez l'identifiant de bundle `local.exportnotes.ExportOneNote`. L'URI générée doit être `msauth.local.exportnotes.ExportOneNote://auth`.
3. Dans **Autorisations d'API**, choisissez **Ajouter une autorisation › Microsoft Graph › Autorisations déléguées**, puis cochez **Notes.Read.All**. `User.Read` est déjà présente. Pour les comptes pro, `Notes.Read` ne suffit pas : Graph refuse alors la lecture (erreur 40004).
4. Dans **Vue d'ensemble**, copiez l'**ID d'application (client)** et l'**ID de l'annuaire (locataire)**.

Si la connexion affiche « approbation de l'administrateur requise », votre organisation exige l'accord d'un administrateur. Il peut le donner dans **Autorisations d'API › Accorder un consentement d'administrateur**.

## 2. Utilisation

1. Ouvrez `ExportOneNote.xcodeproj` et lancez l'app (⌘R).
2. Collez l'ID d'application et l'ID de l'annuaire dans le champ *Locataire*. Un domaine comme `contoso.com` marche aussi. `organizations` ne convient que pour une app multi-organisations.
3. Cliquez sur **Se connecter…**. La page Microsoft s'ouvre ; la session est ensuite gardée dans le trousseau macOS.
4. Choisissez **un** bloc-notes dans le menu *Bloc-notes*. Seules ses sections sont lues, ce qui va bien plus vite. L'app retient ce choix pour la prochaine fois.
5. Cochez les groupes de sections ou sections à exporter. Cocher un groupe coche tout ce qu'il contient. Le menu **Sélection › PARA** coche ce qui s'appelle PROJETS, DOMAINES, RESSOURCES ou ARCHIVES.
6. Choisissez le dossier de destination, puis cliquez sur **Exporter en Markdown**.

## Résultat

```
Destination/
└── Mon carnet/                        ← bloc-notes
    ├── _attachments/                  ← images et pièces jointes de ce bloc-notes
    │   ├── Réunion projet-1.png
    │   └── Compte rendu.pdf
    └── 2.DOMAINES/                    ← groupes de sections, sur autant de niveaux qu'il y en a
        └── ADMINISTRATION/            ← section
            ├── Autre page.md          ← page sans sous-page : un fichier
            └── Réunion projet/        ← page avec sous-pages : un dossier
                ├── Réunion projet.md  ← son propre contenu (si elle en a)
                ├── Suivi.md
                └── Budget/            ← sous-page qui a elle-même des sous-pages
                    └── Détail.md
```

```yaml
---
title: "Réunion projet"
created: 2026-11-02T09:15:00
modified: 2026-11-08T16:08:47
notebook: "Mon carnet"
folder: "Mon carnet/Groupe/Section"
source: OneNote
tags:
  - "important"
  - "question"
---
```

- **Cases à cocher** : `- [ ]` / `- [x]`, avec leur état.
- **Indicateurs OneNote** (Important, Question, À retenir…) : dans la propriété `tags`.
- **Mise en forme** : gras, italique, barré et surligné (`==texte==`, la syntaxe d'Obsidian).
- **Code** : texte en Consolas ou Courier, en `code` ou en bloc ```.
- **Autres contenus** : titres, listes imbriquées, tableaux, liens.
- **Vidéos intégrées** : lien vers la vidéo d'origine.
- **Images** : en pleine résolution, dans le dossier `_attachments` du bloc-notes.
- **Fichiers joints** (PDF, Word…) : dans ce même `_attachments`, avec un lien `📎` dans la page.
- **Pages et sous-pages** : une page sans sous-page devient un fichier `.md`. Une page qui a des sous-pages devient un dossier ; son propre contenu, s'il y en a, va dans un fichier du même nom à l'intérieur (`Réunion projet/Réunion projet.md`).
- **Sauvegardes** : les blocs-notes, groupes et sections dont le nom se termine par `.onebak` ne sont pas proposés.
- **Liens entre pages** : un lien OneNote vers une autre page devient un lien relatif vers son fichier `.md`, si cette page fait partie du même export. Sinon, il reste un lien `onenote:`, qui ouvre OneNote.
- **Ordre du texte** : OneNote place ses blocs de texte librement sur la page ; ils sont remis dans l'ordre de lecture, de haut en bas puis de gauche à droite.
- **Dates** : `created` et `modified` sont en heure locale. Les dates des fichiers sont celles des pages.
- **Obsidian** : si la destination est dans un coffre Obsidian, `created` et `modified` y sont déclarées comme « Date et heure » dans `.obsidian/types.json`.

## Limites

- **Sections protégées par mot de passe** : l'API ne les lit pas. Elles sont signalées dans le journal.
- **Encre et dessins manuscrits** : ils ne sont pas exportés, ou seulement sous forme d'image.
- **Gros volumes** : Microsoft accepte 120 requêtes par minute et 400 par heure et par utilisateur. Chaque page compte pour une requête, chaque image ou fichier joint aussi. L'app reste sous ces limites ; au-delà, elle se met en pause, affiche l'heure de reprise (⏳) et continue toute seule, sans perdre d'image. Une section de 15 pages et 40 images prend environ 45 secondes, mais un carnet de 2 000 pages et images demande environ 5 heures : mieux vaut l'exporter en plusieurs fois.
- **Grosses bibliothèques SharePoint** : un carnet rangé dans une bibliothèque de plus de 5 000 éléments OneNote renvoie l'erreur 10008. C'est une limite de l'API Microsoft.
- **Carnets visibles** : seuls les carnets de votre compte, dans votre OneDrive, sont listés.

## Ligne de commande

Connectez-vous d'abord une fois dans l'app. Ensuite :

```bash
APP=ExportOneNote.app/Contents/MacOS/ExportOneNote
$APP --list                                          # blocs-notes
$APP --notebook "Mon carnet" --list                  # ses groupes et sections
$APP --notebook "Mon carnet" --export "Groupe/Section" --export "Autre section" --to ~/Export
$APP --notebook "Mon carnet" --all --to ~/Export     # tout le bloc-notes
$APP --notebook "Mon carnet" --para --to ~/Export
$APP --convert-html page.html     # test de conversion, sans connexion
```

Options : `--keep-existing` ne remplace pas les fichiers déjà là ; `--no-front-matter` n'écrit pas d'en-tête YAML.
