#!/usr/bin/env python3

import json
import os
import re
from openai import OpenAI
import argparse
import hashlib

client = OpenAI(
    # This is the default and can be omitted
    api_key=os.environ.get("OPENAI_API_KEY"),
)

skipped_files = ["upcoming-work.md"]


def get_text_message(text, language, context=None):
    if context is not None:
        return f"Please translate '{text}' into {language}."
    return f"Please translate {text} into {language} given '{context}' context"


def translate_text(text, language, context=None):
    response = client.chat.completions.create(
        messages=[
            {
                "role": "system",
                "content": "You are a helpful assistant who helps provide translations for developers. You will only return a plain text translation for the given string and no other information or context. Please do not add any quotes around the translated text.",
            },
            {
                "role": "user",
                "content": get_text_message(text, language, context),
            },
        ],
        model="gpt-5.6",
    )

    return response.choices[0].message.content


def localize_xcstrings_copied(seed_file_path, output_file_path):
    # Load the seed file
    with open(seed_file_path, "r", encoding="utf-8") as seed_file:
        data = json.load(seed_file)

    # Ensure the seed file has the required structure
    if "strings" not in data:
        print("Seed file is missing the 'strings' key.")
        return

    # Determine the number of translations for the " " string
    reference_key = " "
    if (
        reference_key not in data["strings"]
        or "localizations" not in data["strings"][reference_key]
    ):
        print(f"Reference key '{reference_key}' is missing from the seed file.")
        return

    reference_translations = data["strings"][reference_key]["localizations"]

    # Collect strings with fewer translations than the reference
    incomplete_translations = {}
    for key, value in data["strings"].items():
        comment = value.get("comment", "")
        incomplete_translations[key] = comment

    # Translate the incomplete translations
    for key in incomplete_translations:
        print(f"Translating '{key}'")
        text = key
        context = incomplete_translations[key]
        data_ref = data["strings"][key]
        if "localizations" not in data_ref:
            data_ref["localizations"] = {}
        print(f"   Reference translations: {data_ref}")
        for language in reference_translations:
            if language in data_ref["localizations"]:
                print(f"   Translation for '{language}' already exists")
                if isinstance(data_ref["localizations"][language], str):
                    print("   Updating translation to new format")
                    data_ref["localizations"][language] = {
                        "stringUnit": {
                            "state": "translated",
                            "value": data_ref["localizations"][language],
                        }
                    }
                continue
            print(f"   Translating into {language}")
            translation = translate_text(text, language, context)
            print(f"   Translated as {translation}")
            data_ref["localizations"][language] = {
                "stringUnit": {"state": "translated", "value": translation}
            }
        print(f"   Updated translations: {data['strings'][key]}")

    # Write the updated translations to the output file
    with open(output_file_path, "w", encoding="utf-8") as output_file:
        json.dump(data, output_file, ensure_ascii=False, indent=4)


def localize_xcstrings(file_path: str):
    localize_xcstrings_copied(file_path, file_path)


def get_doc_page_message(page: str, language: str):
    return f"Please translate the following page into {language}:\n\n```\n{page}\n```"


def translate_page(page: str, language: str):
    response = client.chat.completions.create(
        messages=[
            {
                "role": "system",
                "content": 'You are a helpful assistant who helps provide translations for developers for mdx files. Mdx files are markdown files that can contain JSX. Please translate the strings as a whole respecting the grammar of the page and trying to preserve the original meaning of the page as well as keeping the jsx formatted correctly. You will only return a translation for the given page and no other information or context. Please do not add any quotes or "```" marks around the translated page. Also please don\'t translate `true/false` or the parameter names within the frontmatter header. Please do not translate any of the slugs or links',
            },
            {
                "role": "user",
                "content": get_doc_page_message(page, language),
            },
        ],
        model="gpt-5.6",
    )

    result = response.choices[0].message.content
    if result.startswith("```\n"):
        result = result[4:]
    if result.endswith("```\n"):
        result = result[:-4]
    elif result.endswith("```"):
        result = result[:-4]
    return result


def sha256(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


def read_json(path: str) -> dict:
    with open(path, "r", encoding="utf-8") as file:
        return json.load(file)


def write_json(path: str, data: dict):
    with open(path, "w", encoding="utf-8") as file:
        json.dump(data, file, ensure_ascii=False, indent=4)
        file.write("\n")


def localize_docs(docs_dir: str):
    """Translate docs/pages/en and the labels into every other language there.

    translations.json records the hash of each English source at the time it was
    last translated, so only new and changed text is sent for translation.
    """
    pages_dir = os.path.join(docs_dir, "pages")
    english_dir = os.path.join(pages_dir, "en")
    labels_path = os.path.join(docs_dir, "labels.json")
    state_path = os.path.join(docs_dir, "translations.json")
    labels = read_json(labels_path)
    state = read_json(state_path)

    languages = sorted(
        entry.name
        for entry in os.scandir(pages_dir)
        if entry.is_dir() and entry.name != "en"
    )
    print(f"Languages found: {languages}")

    pages = {}
    for root, _, files in os.walk(english_dir):
        for file in files:
            path = os.path.join(root, file)
            page = os.path.relpath(path, english_dir)
            if file.endswith((".md", ".mdx")) and page not in skipped_files:
                with open(path, "r", encoding="utf-8") as source:
                    pages[page] = source.read()

    for language in languages:
        print(f"Localizing {language}")
        translated = labels.setdefault(language, {})
        for key, text in labels["en"].items():
            if key not in translated or state["labels"].get(key) != sha256(text):
                translated[key] = translate_text(text, language)

        for page, text in pages.items():
            path = os.path.join(pages_dir, language, page)
            if os.path.exists(path) and state["pages"].get(page) == sha256(text):
                continue
            print(f"Translating {page}")
            translation = translate_page(text, language)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as output:
                output.write(translation)

    state["labels"] = {key: sha256(text) for key, text in labels["en"].items()}
    state["pages"].update({page: sha256(text) for page, text in pages.items()})
    write_json(labels_path, labels)
    write_json(state_path, state)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(
        description="Localize strings\nThis localizes by default:\n\n- Shared/Localizable.xcstrings\n\n- Shared/InfoPlist.xcstrings\n\n- The docs website (docs)"
    )

    parser.add_argument(
        "--docs",
        help="Docs directory to localize",
    )

    parser.add_argument(
        "--xcstrings",
        help="Xcstrings file to localize (instead of the default behavior)",
    )

    parsed = parser.parse_args()

    if not parsed.docs and not parsed.xcstrings:
        localize_xcstrings(os.path.join("Shared", "Localizable.xcstrings"))
        localize_xcstrings(os.path.join("Shared", "InfoPlist.xcstrings"))
        localize_docs("docs")

    if parsed.docs:
        localize_docs(parsed.docs)

    if parsed.xcstrings:
        localize_xcstrings(parsed.xcstrings)
