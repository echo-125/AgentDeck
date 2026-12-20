#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, ADNetState) {
    ADNetStateOffline = 0,
    ADNetStateConnecting,
    ADNetStateConnected
};

@class ADNetClient;

@protocol ADNetClientDelegate <NSObject>
- (void)netClient:(ADNetClient *)client didChangeState:(ADNetState)state detail:(NSString *)detail;
- (void)netClient:(ADNetClient *)client didReceiveResult:(NSDictionary *)result;
@end

// Minimal BSD-socket TCP client for the desktop-asr frame protocol.
// All socket work happens on a private thread; the public API never blocks.
@interface ADNetClient : NSObject
@property (nonatomic, weak) id<ADNetClientDelegate> delegate;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) NSInteger port;

- (void)start;
- (void)stop;
- (void)sendAudioStart;
- (void)sendPCM:(NSData *)pcm;
- (void)sendAudioStop;
@end
