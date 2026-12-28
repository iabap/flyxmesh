package io.flyxmesh.android

import io.flyxmesh.android.core.HttpCancellation
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asExecutor
import kotlinx.coroutines.suspendCancellableCoroutine

// Cancelling a blocked HttpURLConnection must also wake a caller waiting on
// another format. Only a result delivered to an active caller can be saved.
@OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
internal suspend fun <T> httpTransfer(
    discard: ((T) -> Unit)? = null,
    read: (HttpCancellation) -> T
): T =
    suspendCancellableCoroutine { continuation ->
        val executor = Dispatchers.IO.asExecutor()
        val transfer = HttpCancellation()
        continuation.invokeOnCancellation { transfer.cancel(executor) }
        executor.execute {
            if (continuation.isActive) {
                val result = runCatching { read(transfer) }
                if (result.isFailure) transfer.cancel(executor)
                if (discard == null || result.isFailure) {
                    continuation.resumeWith(result)
                } else {
                    // A finished file may be handed back while cancellation is already queued on main.
                    val value = result.getOrThrow()
                    continuation.resume(value) {
                        executor.execute { discard(value) }
                    }
                }
            }
        }
    }
