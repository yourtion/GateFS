#include <xpc/xpc.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv) {
    const char *name = "com.example.gatefs.xpcprobe.mach";
    if (argc > 1 && strcmp(argv[1], "client") == 0) {
        xpc_connection_t c = xpc_connection_create_mach_service(name, NULL, 0);
        xpc_connection_set_event_handler(c, ^(xpc_object_t event) {
            char *desc = xpc_copy_description(event);
            printf("client event: %s\n", desc);
            free(desc);
        });
        xpc_connection_resume(c);
        xpc_object_t msg = xpc_dictionary_create(NULL, NULL, 0);
        xpc_dictionary_set_string(msg, "ping", "hi");
        xpc_connection_send_message_with_reply(c, msg, dispatch_get_main_queue(), ^(xpc_object_t reply) {
            char *desc = xpc_copy_description(reply);
            printf("client reply: %s\n", desc);
            free(desc);
            exit(0);
        });
        dispatch_main();
    }
    xpc_connection_t listener = xpc_connection_create_mach_service(name, NULL, XPC_CONNECTION_MACH_SERVICE_LISTENER);
    xpc_connection_set_event_handler(listener, ^(xpc_object_t event) {
        char *desc = xpc_copy_description(event);
        printf("listener event: %s\n", desc);
        free(desc);
        if (xpc_get_type(event) == XPC_TYPE_CONNECTION) {
            xpc_connection_set_event_handler(event, ^(xpc_object_t msg) {
                char *d = xpc_copy_description(msg);
                printf("listener msg: %s\n", d);
                free(d);
                if (xpc_get_type(msg) == XPC_TYPE_DICTIONARY) {
                    xpc_object_t reply = xpc_dictionary_create_reply(msg);
                    xpc_dictionary_set_string(reply, "pong", "ok");
                    xpc_connection_send_message(event, reply);
                }
            });
            xpc_connection_resume(event);
        }
    });
    xpc_connection_activate(listener);
    printf("READY\n");
    fflush(stdout);
    dispatch_main();
}
