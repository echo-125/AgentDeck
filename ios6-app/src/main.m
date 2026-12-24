#import <UIKit/UIKit.h>
#import <signal.h>
#import "ADAppDelegate.h"

int main(int argc, char *argv[]) {
    // A write to a socket whose peer rebooted delivers SIGPIPE, whose default
    // action terminates the process. Sockets also set SO_NOSIGPIPE; ignoring the
    // signal here is the process-wide safety net (C7).
    signal(SIGPIPE, SIG_IGN);
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([ADAppDelegate class]));
    }
}
