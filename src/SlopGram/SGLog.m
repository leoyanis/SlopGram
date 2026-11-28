#import "SGLog.h"

static const unsigned long long kSGLogMax = 400 * 1024;

void SGLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);

    static dispatch_queue_t queue;
    static NSString *path, *old;
    static NSDateFormatter *clock;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("slopgram.log", DISPATCH_QUEUE_SERIAL);
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        path = [docs stringByAppendingPathComponent:@"slopgram-log.txt"];
        old = [docs stringByAppendingPathComponent:@"slopgram-log.old.txt"];
        clock = [NSDateFormatter new];
        clock.dateFormat = @"MM-dd HH:mm:ss.SSS";
    });
    NSDate *now = [NSDate date];
    dispatch_async(queue, ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        unsigned long long size = [[fm attributesOfItemAtPath:path error:nil] fileSize];
        if (size > kSGLogMax) {
            [fm removeItemAtPath:old error:nil];
            [fm moveItemAtPath:path toPath:old error:nil];
        }
        NSData *line = [[NSString stringWithFormat:@"%@ %@\n", [clock stringFromDate:now], message] dataUsingEncoding:NSUTF8StringEncoding];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!handle) {
            [line writeToFile:path atomically:NO];
            return;
        }
        [handle seekToEndOfFile];
        [handle writeData:line];
        [handle closeFile];
    });
}
