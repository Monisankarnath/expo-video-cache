import { useEffect, useState } from "react";
import { View, ActivityIndicator } from "react-native";
import { startServer } from "./utils/videoCache";
import Home from "./components/Home";
import Stream from "./components/Stream";

export default function App() {
  const [isReady, setIsReady] = useState(false);
  const [isWatching, setIsWatching] = useState(false);
  // How many upcoming videos to load while the current one plays.
  const [preload, setPreload] = useState(2);

  useEffect(() => {
    const init = async () => {
      try {
        await startServer(); // Wait for native server to confirm start
        setIsReady(true);
      } catch (e) {
        console.error("Failed to start server", e);
        // Even if it fails, we should probably let the app load (without caching)
        setIsReady(true);
      }
    };
    init();
  }, []);

  if (!isReady) {
    return (
      <View style={{ flex: 1, justifyContent: "center", alignItems: "center" }}>
        <ActivityIndicator size="large" color="#000" />
      </View>
    );
  }

  // Only one screen is mounted at a time, so going back releases every player.
  if (!isWatching) {
    return (
      <Home
        preload={preload}
        onChangePreload={setPreload}
        onOpen={() => setIsWatching(true)}
      />
    );
  }

  return <Stream preload={preload} onBack={() => setIsWatching(false)} />;
}
