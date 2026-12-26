# Recipe Manager

A Flutter desktop app for managing a personal recipe ebook. It reads and writes a local EPUB file directly, letting you add new recipes, edit existing ones, and reorganise chapters — without needing a separate ebook editor.

## Features

- **Add recipes** — fill in a title, description, ingredients (with optional labelled sections), method, and footnote, then choose where in the book to insert the new recipe.
- **Edit recipes** — select any existing recipe from the book to load and modify it.
- **Rich text formatting** — description and method fields use a WYSIWYG editor (bold, italic, underline, strikethrough, colour, lists, links) instead of plain text.
- **Measurement conversion** — entering a quantity in imperial automatically fills in the metric equivalent (and vice versa), using built-in conversion rules.
- **Reorder recipes and chapters** — a two-panel drag-and-drop screen lets you reorder chapters on the left and drag individual recipes between chapters on the right.
- **Chapter management** — add new chapters, rename existing ones, delete them (recipes are moved to the unchaptered group), and drag them into any order. New chapters are written as proper chapter title pages in the EPUB.
- **Import from a web page** — paste a recipe URL and the app fetches the page and uses your configured LLM to parse it into a new recipe, ready to review and edit. LLM settings support separate vision and text models, since a single Ollama model rarely does both well.
- **Import from pasted text** — paste any recipe text (e.g. copied from an email or note) and the app uses your configured LLM to parse it into a new recipe.
- **Reorder screen as the main hub** — the app opens straight into the chapter/recipe reorder screen, with add, edit, import, and delete actions available directly on each row.
- **Delete recipes from the reorder screen** — remove a recipe directly from the reorder list, without opening it first.
- **Share through GitHub** — set a repo under *GitHub Sharing…* and the app offers to upload the book after each save, and to update it on opening when the repo has a different book of the same name. Uploads are refused if someone else has changed the book since you last synced; you then choose whether to keep your version as a separate file or replace it. Needs `git` and an SSH key with write access to the repo.
- **Open in Inkworm** — a toolbar button launches the sibling Inkworm ePub reader with the currently open book.

## Architecture

- **Flutter** desktop app (macOS, Linux, Windows); Material 3 design.
- **Riverpod** (`FutureProvider` / `NotifierProvider`) for state management.
- **`EpubService`** reads and writes the EPUB ZIP directly using the `archive` package — no intermediate format. It parses `toc.ncx`, `content.opf`, the HTML table of contents, and individual XHTML recipe files.
- **`GitHubSyncService`** runs the system `git` against a private bare clone, recording the version each book was last synced from to detect conflicting changes. It never force-pushes.
- The EPUB path is hardcoded in `EpubService` to the Calibre library location.

## Requirements

- Flutter SDK ≥ 3.11
- The EPUB file at the path configured in `lib/epub_service.dart`

## Commands

```bash
# Install dependencies
flutter pub get

# Run in development
flutter run -d macos
flutter run -d linux
flutter run -d windows

# Build release
flutter build macos --release --no-tree-shake-icons
flutter build linux --release
flutter build windows --release

# Lint
flutter analyze

# Tests
flutter test

# Regenerate app icons after changing assets/icon.png
dart run flutter_launcher_icons
```
