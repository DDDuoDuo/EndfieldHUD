#pragma once
#include "modules/app_shortcut_model.hpp"
namespace endfield::native {
modules::ShortcutTextRules nativeShortcutTextRules();
// AppShortcutStore.folderMetadata's name: `shown` without control and format
// characters (CharacterSet.controlCharacters), trimmed, cut to the 128
// characters a shortcut name may have; empty when nothing is left.
std::string shortcutFolderName(std::string_view shown);
}
