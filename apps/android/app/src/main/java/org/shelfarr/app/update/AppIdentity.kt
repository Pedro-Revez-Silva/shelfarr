package org.shelfarr.app.update

import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.content.pm.Signature
import android.os.Build
import java.io.File
import java.security.MessageDigest

data class AppIdentity(
    val packageName: String,
    val versionCode: Long,
    val versionName: String?,
    val signers: Set<String>,
    val minSdk: Int? = null,
)

interface PackageInspector {
    fun installed(): AppIdentity

    fun archive(file: File): AppIdentity?
}

class AndroidPackageInspector(private val context: Context) : PackageInspector {
    private val packages: PackageManager get() = context.packageManager

    override fun installed(): AppIdentity {
        val info = packageInfo { flags -> packages.getPackageInfo(context.packageName, flags) }
            ?: error("The installed package is unreadable")
        return identity(info) ?: error("The installed package has no signing certificate")
    }

    override fun archive(file: File): AppIdentity? {
        val info = packageInfo { flags -> packages.getPackageArchiveInfo(file.path, flags) } ?: return null
        info.applicationInfo?.apply {
            sourceDir = file.path
            publicSourceDir = file.path
        }
        return identity(info)
    }

    @Suppress("DEPRECATION")
    @SuppressLint("PackageManagerGetSignatures")
    private fun packageInfo(read: (Int) -> PackageInfo?): PackageInfo? {
        val flags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            PackageManager.GET_SIGNING_CERTIFICATES
        } else {
            PackageManager.GET_SIGNATURES
        }
        return try {
            read(flags)
        } catch (_: PackageManager.NameNotFoundException) {
            null
        }
    }

    @Suppress("DEPRECATION")
    private fun identity(info: PackageInfo): AppIdentity? {
        val signatures: Array<Signature>? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.signingInfo?.apkContentsSigners
        } else {
            info.signatures
        }
        val signers = signatures.orEmpty().map { digest(it.toByteArray()) }.toSet()
        if (signers.isEmpty()) return null
        val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) info.longVersionCode else info.versionCode.toLong()
        return AppIdentity(
            packageName = info.packageName,
            versionCode = versionCode,
            versionName = info.versionName,
            signers = signers,
            minSdk = info.applicationInfo?.minSdkVersion,
        )
    }

    private fun digest(bytes: ByteArray): String = MessageDigest.getInstance("SHA-256").digest(bytes).toHex()
}
