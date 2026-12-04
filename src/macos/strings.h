#import <Foundation/Foundation.h>

/* Two-language UI copy for the approved redesign.
 * Keys are the English source strings, so an untranslated key still reads
 * naturally instead of showing a placeholder identifier. */
NSString* AscoltoText(NSString* english);

/* "it" or "en". nil follows the system language. */
void AscoltoSetUILanguage(NSString* code);
/* Display name for a transcription language code, in the interface language. */
NSString* AscoltoLanguageName(NSString* code);
NSString* AscoltoUILanguage(void);
NSString* AscoltoSystemLanguage(void);
void AscoltoSetFollowSystemLanguage(BOOL follow);
BOOL AscoltoFollowsSystemLanguage(void);
/* Persisted preference value ("system", "it", "en"). */
NSString* AscoltoUILanguagePreference(void);
void AscoltoSetUILanguagePreference(NSString* preference);

#define ASTR(key) AscoltoText(key)
