#ifndef REMOZIO_PRODUCTION_CHILD_OUTPUT_HELPER_H
#define REMOZIO_PRODUCTION_CHILD_OUTPUT_HELPER_H
#include <stdbool.h>
#include <sys/types.h>
/* Where a control failed. The number is the only thing that a failed run prints. */
enum output_helper_stage {
    output_helper_passed, output_helper_setup, output_helper_start, output_helper_first_output, output_helper_user, output_helper_groups,
    output_helper_descriptors, output_helper_report, output_helper_exit, output_helper_end_of_output, output_helper_cleanup
};
/* Starts the product's output helper. As Root it must become the given user, copy the output and end.
 * With `refused`, it must end with EX_NOPERM and copy nothing. */
int output_helper_control(const char *path, uid_t uid, gid_t gid, bool refused);
/* Checks the observations on this process, whose identity is known. */
bool output_helper_observations_work(void);
#endif
