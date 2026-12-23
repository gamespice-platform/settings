class_name GSSettingsStore
extends RefCounted

## Where a settings document lives. Subclass to put it somewhere else.
##
## Two implementations ship: [GSSettingsStoreMemory] for a suite and [GSSettingsStoreFile]
## for a player's own machine. The player's site account is not a store: it is slow and may
## be away, so runtime/gs_settings_account_sync.gd copies to and from it after the fact.
## [GSSettingsManager.remote_store] takes any subclass.
##
## [b]A document is addressed by (namespace, profile).[/b] The namespace is the game, or a
## name several games deliberately share; the profile is the person. Both are part of the
## address rather than of the document, so one store serves every game a launcher installs
## and a shared namespace is a path rather than a merge.
##
## The parameter is spelled [code]app_namespace[/code] throughout because
## [code]namespace[/code] is a reserved word in GDScript — and the error it produces is
## "Expected parameter name", which points at the punctuation rather than at the word.

## True when the last [method load_document] found a document it could not read. The load still succeeds, empty,
## so a corrupt file never stops a game booting; a caller for whom that is not "nothing saved" asks here.
var unreadable: bool = false


## Reads a document. A missing one is an empty dictionary and a success, not a failure.
##
## [b]That distinction is the whole interface.[/b] "Nobody has ever saved settings here"
## is the first run of every installation, and a store that reports it as an error makes
## every caller write the same two-line special case — which is the case somebody gets
## wrong, and then a first run is a crash.
func load_document(_app_namespace: StringName, _profile: StringName) -> GSResult:
	return GSResult.fail(GSError.CODE_UNSUPPORTED, "this store cannot read")


## Writes a document, replacing whatever was there.
func save_document(
	_app_namespace: StringName, _profile: StringName, _document: Dictionary
) -> GSResult:
	return GSResult.fail(GSError.CODE_UNSUPPORTED, "this store cannot write")


## Forgets a document entirely.
func clear_document(_app_namespace: StringName, _profile: StringName) -> GSResult:
	return GSResult.fail(GSError.CODE_UNSUPPORTED, "this store cannot clear")


## Whether this store can be written to at all.
##
## A read-only store is a legitimate deployment — a locked-down machine, a demo kiosk, a
## browser that refused its storage quota — and a manager that knows it is read-only can
## say "your settings will not be kept" once, instead of failing every save silently.
func writable() -> bool:
	return true


func store_name() -> String:
	return "none"
