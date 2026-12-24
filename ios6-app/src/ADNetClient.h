//
//  ADNetClient.h — TCP client for the voice-device-v2 protocol.
//

#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, ADNetState) {
    ADNetStateOffline = 0,
    ADNetStateConnecting = 1,
    ADNetStateConnected = 2,
    /// Automatic retries stopped after `maxAutoRetries` consecutive connect
    /// failures. Call `reconnectNow` to reset the counter and retry.
    ADNetStateStopped = 3,
};

@class ADNetClient;

@protocol ADNetClientDelegate <NSObject>
- (void)netClient:(ADNetClient *)client didChangeState:(ADNetState)state detail:(NSString *)detail;
- (void)netClient:(ADNetClient *)client didReceiveResult:(NSDictionary *)result;
@optional
/// Called once per successful `HELLO_ACK`.
- (void)netClient:(ADNetClient *)client didHandshake:(NSDictionary *)ack;
@end

@interface ADNetClient : NSObject

@property (nonatomic, weak) id<ADNetClientDelegate> delegate;
@property (nonatomic, copy) NSString *host;
@property (nonatomic, assign) NSInteger port;
/// Reported in the `HELLO` frame so the PC can name this device.
@property (nonatomic, copy) NSString *deviceName;
/// Maximum consecutive connect failures before pausing automatic retries until
/// `reconnectNow` is called. Defaults to 10; 0 means retry indefinitely.
@property (nonatomic, assign) NSUInteger maxAutoRetries;

@property (nonatomic, readonly) ADNetState state;

- (void)start;
- (void)stop;

/// Drops the current connection and reconnects immediately. Used by the manual
/// "reconnect" button; the automatic path needs no help.
- (void)reconnectNow;

- (void)sendAudioStart;
- (void)sendPCM:(NSData *)pcm;
- (void)sendAudioStop;
/// Sends a `KEY_ACTION` (`0x09`) frame (`@"backspace"` or `@"enter"`) when
/// connected and handshake-ACKed. Returns YES if the frame was enqueued.
- (BOOL)sendKeyAction:(NSString *)key;

@end
