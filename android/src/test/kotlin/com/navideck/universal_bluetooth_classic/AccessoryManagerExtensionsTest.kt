package com.navideck.universal_bluetooth_classic

import android.bluetooth.BluetoothClass
import android.bluetooth.BluetoothDevice
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/*
 * Unit tests for the Android value mapping done before values cross the Pigeon
 * boundary. Run them from the command line by running `./gradlew testDebugUnitTest`
 * in the `example/android/` directory, or directly from IDEs that support JUnit.
 */

internal class AccessoryManagerExtensionsTest {
  @Test
  fun toDeviceType_mapsBluetoothDeviceTypes() {
    assertEquals(DeviceType.CLASSIC, BluetoothDevice.DEVICE_TYPE_CLASSIC.toDeviceType())
    assertEquals(DeviceType.LE, BluetoothDevice.DEVICE_TYPE_LE.toDeviceType())
    assertEquals(DeviceType.DUAL, BluetoothDevice.DEVICE_TYPE_DUAL.toDeviceType())
    assertEquals(DeviceType.UNKNOWN, BluetoothDevice.DEVICE_TYPE_UNKNOWN.toDeviceType())
    assertNull(5.toDeviceType())
  }

  @Test
  fun toDeviceClass_mapsBluetoothMajorClasses() {
    assertEquals(DeviceClass.AUDIO_VIDEO, BluetoothClass.Device.Major.AUDIO_VIDEO.toDeviceClass())
    assertEquals(DeviceClass.COMPUTER, BluetoothClass.Device.Major.COMPUTER.toDeviceClass())
    assertEquals(DeviceClass.HEALTH, BluetoothClass.Device.Major.HEALTH.toDeviceClass())
    assertEquals(DeviceClass.IMAGING, BluetoothClass.Device.Major.IMAGING.toDeviceClass())
    assertEquals(DeviceClass.MISC, BluetoothClass.Device.Major.MISC.toDeviceClass())
    assertEquals(DeviceClass.NETWORKING, BluetoothClass.Device.Major.NETWORKING.toDeviceClass())
    assertEquals(DeviceClass.PERIPHERAL, BluetoothClass.Device.Major.PERIPHERAL.toDeviceClass())
    assertEquals(DeviceClass.PHONE, BluetoothClass.Device.Major.PHONE.toDeviceClass())
    assertEquals(DeviceClass.UNCATEGORIZED, BluetoothClass.Device.Major.UNCATEGORIZED.toDeviceClass())
    assertEquals(DeviceClass.WEARABLE, BluetoothClass.Device.Major.WEARABLE.toDeviceClass())
    assertNull(0x0A00.toDeviceClass())
  }
}
