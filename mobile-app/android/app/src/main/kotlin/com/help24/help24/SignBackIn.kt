package com.help24.help24

import android.app.Activity
import android.os.CancellationSignal
import androidx.core.content.ContextCompat
import androidx.credentials.CredentialManager
import androidx.credentials.CredentialManagerCallback
import androidx.credentials.CustomCredential
import androidx.credentials.GetCredentialRequest
import androidx.credentials.GetCredentialResponse
import androidx.credentials.exceptions.GetCredentialCancellationException
import androidx.credentials.exceptions.GetCredentialException
import androidx.credentials.exceptions.NoCredentialException
import com.google.android.libraries.identity.googleid.GetGoogleIdOption
import com.google.android.libraries.identity.googleid.GoogleIdTokenCredential
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * "Sign back in to Help24 with Google": Android's Credential Manager sheet,
 * offering ONLY Google accounts that have signed in to Help24 before
 * (filterByAuthorizedAccounts) and NEVER signing anyone in without a tap
 * (autoSelect off). When and whether to offer it is decided in Dart
 * (lib/services/sign_back_in.dart); this only asks Android.
 *
 * Answers a map: {"result": "signedIn", "idToken", "email", "name"} after
 * "Continue as …", {"result": "dismissed"} when the person closed it,
 * {"result": "none"} when this phone has no returning account (nothing was
 * shown), {"result": "error", "message"} otherwise.
 */
class SignBackIn(private val activity: Activity, messenger: BinaryMessenger) {
    init {
        MethodChannel(messenger, "com.help24.help24/sign_back_in").setMethodCallHandler { call, result ->
            when (call.method) {
                "offer" -> offer(result)
                else -> result.notImplemented()
            }
        }
    }

    private fun offer(result: MethodChannel.Result) {
        // The OAuth web client id the google-services plugin writes into
        // resources; the Firebase ID token is minted for it.
        val resId = activity.resources.getIdentifier("default_web_client_id", "string", activity.packageName)
        if (resId == 0) {
            result.success(mapOf("result" to "error", "message" to "no default_web_client_id"))
            return
        }
        val option = GetGoogleIdOption.Builder()
            .setFilterByAuthorizedAccounts(true)
            .setAutoSelectEnabled(false)
            .setServerClientId(activity.getString(resId))
            .build()
        val request = GetCredentialRequest.Builder().addCredentialOption(option).build()

        CredentialManager.create(activity).getCredentialAsync(
            activity,
            request,
            CancellationSignal(),
            ContextCompat.getMainExecutor(activity),
            object : CredentialManagerCallback<GetCredentialResponse, GetCredentialException> {
                override fun onResult(response: GetCredentialResponse) {
                    val credential = response.credential
                    if (credential is CustomCredential &&
                        credential.type == GoogleIdTokenCredential.TYPE_GOOGLE_ID_TOKEN_CREDENTIAL
                    ) {
                        val google = GoogleIdTokenCredential.createFrom(credential.data)
                        result.success(
                            mapOf(
                                "result" to "signedIn",
                                "idToken" to google.idToken,
                                "email" to google.id,
                                "name" to google.displayName,
                            ),
                        )
                    } else {
                        result.success(mapOf("result" to "error", "message" to "unexpected credential"))
                    }
                }

                override fun onError(e: GetCredentialException) {
                    val answer = when (e) {
                        is GetCredentialCancellationException -> mapOf("result" to "dismissed")
                        is NoCredentialException -> mapOf("result" to "none")
                        else -> mapOf("result" to "error", "message" to (e.type))
                    }
                    result.success(answer)
                }
            },
        )
    }
}
