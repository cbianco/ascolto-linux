#ifndef ASCOLTO_LIVE_REFINER_H
#define ASCOLTO_LIVE_REFINER_H

#include "ascolto/live_translation.h"

#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The installed model that re-decodes the recent audio of a live call. */
#define ASCOLTO_LIVE_REFINER_MODEL "whisper-turbo-q5"

/* The context owns a private STT session, loaded on the first refine call on
 * the refinement thread. Create and destroy are called by the session owner. */
typedef struct ascolto_live_refiner_context ascolto_live_refiner_context_t;

ascolto_live_refiner_context_t *ascolto_live_refiner_create(ascolto_local_models_t *models);
void ascolto_live_refiner_destroy(ascolto_live_refiner_context_t *context);
/* The callback descriptor to pass to ascolto_live_runtime_start_with_refiner.
 * It lives in the context, so the context must outlive the runtime. */
const ascolto_live_refiner_t *ascolto_live_refiner_interface(
    const ascolto_live_refiner_context_t *context);

#ifdef __cplusplus
}
#endif

#endif
