import { clearVideoCacheAsync } from "expo-video";
import React, { useState } from "react";
import { Platform, StyleSheet, Text, TouchableOpacity, View } from "react-native";
import { clearCache } from "../utils/videoCache";

type Props = {
  preload: number;
  onChangePreload: (preload: number) => void;
  onOpen: () => void;
};

/**
 * The start screen. It has no players, so the cache can always be cleared here:
 * expo-video can't clear its cache while any player exists.
 */
export default function Home({ preload, onChangePreload, onOpen }: Props) {
  const [message, setMessage] = useState("");
  const [isClearing, setIsClearing] = useState(false);

  const handleClear = async () => {
    setIsClearing(true);
    try {
      // iOS: videos are cached by expo-video-cache | Android: by expo-video
      await (Platform.OS === "ios" ? clearCache() : clearVideoCacheAsync());
      setMessage("Cache cleared");
    } catch (e) {
      console.error("Failed to clear cache", e);
      setMessage("Failed to clear cache");
    }
    setIsClearing(false);
  };

  return (
    <View style={styles.container}>
      <Text style={styles.title}>expo-video-cache</Text>

      <Text style={styles.label}>Videos to preload</Text>
      <View style={styles.options}>
        {[0, 1, 2].map((count) => (
          <TouchableOpacity
            key={count}
            style={[styles.option, count === preload && styles.selected]}
            onPress={() => onChangePreload(count)}
          >
            <Text style={[styles.optionText, count === preload && styles.selectedText]}>
              {count === 0 ? "Off" : `Next ${count}`}
            </Text>
          </TouchableOpacity>
        ))}
      </View>

      <TouchableOpacity
        style={[styles.button, styles.selected]}
        onPress={onOpen}
        disabled={isClearing}
      >
        <Text style={[styles.buttonText, styles.selectedText]}>Open videos</Text>
      </TouchableOpacity>
      <TouchableOpacity style={styles.button} onPress={handleClear} disabled={isClearing}>
        <Text style={styles.buttonText}>Clear cache</Text>
      </TouchableOpacity>
      <Text style={styles.message}>{message}</Text>
    </View>
  );
}

const styles = StyleSheet.create({
  container: {
    flex: 1,
    justifyContent: "center",
    padding: 24,
    gap: 12,
    backgroundColor: "#000",
  },
  title: {
    color: "#fff",
    fontSize: 28,
    fontWeight: "bold",
    marginBottom: 24,
  },
  label: {
    color: "#fff",
    fontSize: 16,
    fontWeight: "bold",
  },
  options: {
    flexDirection: "row",
    gap: 8,
    marginBottom: 12,
  },
  option: {
    flex: 1,
    alignItems: "center",
    paddingVertical: 12,
    borderRadius: 12,
    backgroundColor: "#222",
  },
  optionText: {
    color: "#fff",
    fontSize: 15,
  },
  button: {
    alignItems: "center",
    paddingVertical: 16,
    borderRadius: 12,
    backgroundColor: "#222",
  },
  buttonText: {
    color: "#fff",
    fontSize: 16,
    fontWeight: "bold",
  },
  selected: {
    backgroundColor: "#fff",
  },
  selectedText: {
    color: "#000",
  },
  message: {
    color: "#ccc",
    fontSize: 14,
  },
});
