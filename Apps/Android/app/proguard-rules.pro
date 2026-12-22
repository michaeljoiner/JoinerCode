-keepattributes *Annotation*, InnerClasses
-keepclassmembers class com.joinercode.android.** { *** Companion; }
-keepclasseswithmembers class com.joinercode.android.** { kotlinx.serialization.KSerializer serializer(...); }
# Room creates its generated database by reflection (WorkManager has one, opened at app start). R8's full
# mode drops the unused-looking constructor, and the release app then crashes on launch.
-keep class * extends androidx.room.RoomDatabase { <init>(); }
