//
//  MLAdaptiveBitrateController.h
//  Moonlight for macOS
//

#import <Foundation/Foundation.h>

@class HttpManager;

// Client side of Foundation Sunshine's /api/abr protocol. The host owns the
// decisions: this object enables ABR for the running session, reports network
// feedback about once per second and logs what the host answers.
@interface MLAdaptiveBitrateController : NSObject

// ceilingKbps (0 = none) is the pre-stream probe result; it bounds how far the
// host may raise the bitrate above the configured value.
- (instancetype)initWithHttpManager:(HttpManager *)httpManager
                 initialBitrateKbps:(int)initialBitrateKbps
                        ceilingKbps:(int)ceilingKbps;

// The host this controller talks to (its uuid). -start stops every other running controller with the same key:
// the host matches /api/abr requests by client address, so only one controller per host may run. Set before -start.
@property (nonatomic, copy) NSString *hostKey;

- (void)start;
// Stops the controller and tells the host to turn ABR off for this client.
- (void)stop;
// Stops the controller without telling the host: used when the stream is being replaced (reconnect). The host
// matches /api/abr requests by the client's address, so a late "disable" from the old stream would turn ABR off for
// the new one.
- (void)stopForReconnect;

// Thread safe. packetLossPercent is the share of frames lost to the network in
// the latest measurement window; droppedFrames counts frames dropped in it.
- (void)updatePacketLossPercent:(double)packetLossPercent
                          rttMs:(double)rttMs
                      decodeFps:(double)decodeFps
                  droppedFrames:(int)droppedFrames;

@end
