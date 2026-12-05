/*
 * The status scrape: one diag invocation, handed to the browser raw.
 *
 * Parsing stays on the browser side deliberately -- diag echoes each command
 * after its "RTK.0> " prompt, so the reply splits back into sections there, and
 * adding a status field costs no C at all.
 */

#ifndef CONFD_STATUS_H
#define CONFD_STATUS_H

/* Where the hwmon devices are; main.c lets a second argument replace it, so make smoke can stub it. */
extern const char *hwmon_root;

void emit_status_json(int fd);
/* Which PON this boot is: 1 EPON, 0 GPON, -1 when the kernel does not say
 * (an image before EPON, a stock slot). pon_is_epon() is the first alone. */
int pon_kind(void);
int pon_is_epon(void);
const char *login_pon_state(void);
void emit_ponload_json(int fd);
void emit_l2_json(int fd);
void emit_log_json(int fd);
void emit_diag_bundle(int fd);

#endif /* CONFD_STATUS_H */
