import unittest

from classify_base_failure import classify


class BaseFailureTest(unittest.TestCase):
    version = "0.18.0-dev.2032+ce820ab09"
    metadata = "src/core/deserialize.zig:543:58: error: missing struct field: metadata"
    array_list = ("src/helpers/streaming.zig:13:17: error: root source file struct "
                  "'std' has no member named 'ArrayListUnmanaged'")
    summary = "error: 2 compilation errors"

    def test_only_known_nightly_failure_is_classified(self):
        log = "\n".join([self.metadata, "some source context", self.array_list, self.summary])
        self.assertEqual(classify("master", self.version, log), [self.metadata, self.array_list])
        self.assertIsNone(classify("0.17.1", "0.17.1", log))
        self.assertIsNone(classify("master", "0.19.0-dev.1", log))

    def test_missing_duplicate_or_unrelated_errors_are_fatal(self):
        other = "src/core/deserialize.zig:12:34: error: type mismatch"
        for lines in [
            [self.metadata, self.summary],
            [self.metadata, self.metadata, self.summary],
            [self.array_list, self.array_list, self.summary],
            [other, self.array_list, self.summary],
            [self.metadata, self.array_list, other, self.summary],
            [self.metadata, self.array_list, self.summary, "error: OutOfMemory"],
            [self.metadata, self.array_list, "error: 3 compilation errors"],
            ["error: OutOfMemory"],
        ]:
            with self.subTest(lines=lines):
                self.assertIsNone(classify("master", self.version, "\n".join(lines)))
