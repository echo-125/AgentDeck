//
//  ADNetClient.h — TCP client for the voice-device-v2 protocol.
//

#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, ADNetState) {
    ADNetStateOffline = 0,
    ADNetStateConnecting = 1,
    ADNetStateConnected = 2,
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

@property (nonatomic, readonly) ADNetState state;

- (void)start;
- (void)stop;

/// Drops the current connection and reconnects immediately. Used by the manual
/// "reconnect" button; the automatic path needs no help.
- (void)reconnectNow;

- (void)sendAudioStart;
- (void)sendPCM:(NSData *)pcm;
- (void)sendAudioStop;

@end
