package haxeon.credentials.tests;

import haxeon.credentials.Credentials;
import std.bytes.Bytes;

class CredentialsSmoke {
	static function main():Void {
		var service = 'org.nativekit.haxeon.tests.${(std.time.Clock.unixTime() * 1000000).toInt()}';
		var account = "binary round trip";
		var secret = Bytes.alloc(5);
		secret.set(0, 0);
		secret.set(1, 0x42);
		secret.set(2, 0xff);
		secret.set(3, 0);
		secret.set(4, 0x7e);
		var stored = false;
		var read:Null<Bytes> = null;
		try {
			Credentials.set(service, account, secret).unwrap();
			stored = true;
			read = Credentials.get(service, account).unwrap();
			if (read == null || read.length != secret.length)
				throw new Exception("credential round trip returned the wrong size");
			for (index in 0...secret.length) {
				if (read.get(index) != secret.get(index))
					throw new Exception("credential round trip changed the stored bytes");
			}
			Credentials.delete(service, account).unwrap();
			stored = false;
			if (Credentials.get(service, account).unwrap() != null)
				throw new Exception("deleted credential remained available");
		} catch (error:Exception) {
			cleanup(service, account, stored, secret, read);
			throw error;
		}
		cleanup(service, account, stored, secret, read);
	}

	static function cleanup(service:String, account:String, stored:Bool, secret:Bytes, read:Null<Bytes>):Void {
		try {
			if (stored)
				_ = Credentials.delete(service, account);
		} catch (error:Exception) {
			wipe(secret);
			wipe(read);
			throw error;
		}
		wipe(secret);
		wipe(read);
	}

	static function wipe(bytes:Null<Bytes>):Void {
		if (bytes != null) {
			for (index in 0...bytes.length)
				bytes.set(index, 0);
		}
	}
}
