// vm_notify — Darwin notification helper for VoiceMic PoC automated checks.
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
        if (!strcmp(cmd, "down")) return Post("com.he2000.voicemic.home.down");
        if (!strcmp(cmd, "up")) return Post("com.he2000.voicemic.home.up");
        if (!strcmp(cmd, "start")) return Post("com.he2000.voicemic.ptt.start");
        if (!strcmp(cmd, "stop")) return Post("com.he2000.voicemic.ptt.stop");
        if (!strcmp(cmd, "snapshot")) return Post("com.he2000.voicemic.snapshot");
        if (!strcmp(cmd, "diag")) return Post("com.he2000.voicemic.diag");
        if (!strcmp(cmd, "hold")) {
            double sec = argc > 2 ? atof(argv[2]) : 2.0;
            if (sec < 0.3) sec = 0.3;
            if (sec > 60.0) sec = 60.0;
            Post("com.he2000.voicemic.ptt.start");
            usleep((useconds_t)(sec * 1000000.0));
            return Post("com.he2000.voicemic.ptt.stop");
        }
        printf("usage: vm_notify down|up|start|stop|hold <s>|snapshot|diag\n");
        return 2;
    }
}
