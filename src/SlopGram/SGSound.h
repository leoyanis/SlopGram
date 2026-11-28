#import <Foundation/Foundation.h>

// Instagram's own video player (FNF, in FBSharedFramework) plays Reels and feed sound through
// AudioQueue, which AVFoundation's mute flags never reach. Every output AudioQueue an Instagram
// image creates goes to volume 0 while SlopGram says quiet, and gets back whatever volume
// Instagram last asked for once it isn't.

#ifdef __cplusplus
extern "C" {
#endif

void SGSoundInstall(void);
void SGSoundSetQuiet(BOOL quiet);

// Testing and diagnostics
NSInteger SGSoundQueueCount(void);
NSInteger SGSoundAudibleQueueCount(void);   // actual volume above zero
float SGSoundActualVolume(void *queue);      // what the queue really plays at

#ifdef __cplusplus
}
#endif
