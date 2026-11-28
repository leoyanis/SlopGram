#import <Foundation/Foundation.h>

// A small diagnostic log in the app's Documents folder (slopgram-log.txt), so what SlopGram
// decided on a real phone can be read back afterwards. Only changes get logged; it rolls over
// at a few hundred KB. Nothing leaves the phone.

#ifdef __cplusplus
extern "C" {
#endif

void SGLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

#ifdef __cplusplus
}
#endif
