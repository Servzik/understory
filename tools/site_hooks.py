"""MkDocs hook: publish the flashcard CSVs, which live outside docs/, as downloads under /flashcards/."""
from pathlib import Path

from mkdocs.structure.files import File


def on_files(files, config):
    root = Path(config.config_file_path).parent
    for csv in sorted((root / "flashcards").glob("*.csv")):
        files.append(File.generated(config, f"flashcards/{csv.name}", abs_src_path=str(csv)))
    return files
