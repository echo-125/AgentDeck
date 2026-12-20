// ad_notify — Darwin notification helper for AgentDeck device checks.
//
// Posts exactly the notifications the tweak and app use, so the whole
// trigger → record → send path can be exercised from a shell without touching
// the phone. This is a test tool, not part of the shipped app.
#import <Foundation/Foundation.h>
#import <notify.h>
#import <stdlib.h>
#import <string.h>
#import <unistd.h>

static int Post(const char *name) {
    uint32_t s = notify_post(name);
    printf("%s posted (status=%u)\n", name, s);
    return s == NOTIFY_STATUS_OK ? 0 : 1;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        const char *cmd = argc > 1 ? argv[1] : "help";
        if (!strcmp(cmd, "down")) return Post("com.he2000.agentdeck.home.down");
        if (!strcmp(cmd, "up")) return Post("com.he2000.agentdeck.home.up");
        if (!strcmp(cmd, "start")) return Post("com.he2000.agentdeck.ptt.start");
        if (!strcmp(cmd, "stop")) return Post("com.he2000.agentdeck.ptt.stop");
        if (!strcmp(cmd, "toggle")) return Post("com.he2000.agentdeck.toggle.flip");
        if (!strcmp(cmd, "settings")) return Post("com.he2000.agentdeck.settings.changed");
        if (!strcmp(cmd, "hold")) {
            double sec = argc > 2 ? atof(argv[2]) : 2.0;
            if (sec < 0.3) sec = 0.3;
            if (sec > 60.0) sec = 60.0;
            Post("com.he2000.agentdeck.ptt.start");
            usleep((useconds_t)(sec * 1000000.0));
            return Post("com.he2000.agentdeck.ptt.stop");
        }
        printf("usage: ad_notify down|up|start|stop|toggle|settings|hold <s>\n");
        return 2;
    }
}
