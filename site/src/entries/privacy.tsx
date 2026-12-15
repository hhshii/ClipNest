import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { AppProvider } from "../lib/appContext.tsx";
import { PrivacyPage } from "../pages/PrivacyPage.tsx";
import "../styles/global.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <AppProvider>
      <PrivacyPage />
    </AppProvider>
  </StrictMode>,
);
