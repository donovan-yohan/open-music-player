#import "../Runner/FLX4TransportABI.h"
#import <just_audio/JustAudioPlugin.h>

NSObject * _Nonnull SQRFixtureInstall(void);
void SQRFixtureEnterSeek(void);
void SQRFixtureDropOutput(void);
void SQRFixtureFinishSeek(void);
BOOL SQRFixtureLegacyInit(void);
void SQRFixtureLegacyStop(void);
uint64_t SQRFixtureSealedOwner(void);
