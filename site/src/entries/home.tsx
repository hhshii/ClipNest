import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import { AppProvider } from "../lib/appContext.tsx";
import { HomePage } from "../pages/HomePage.tsx";
import "../styles/global.css";

createRoot(document.getElementById("root")!).render(
  <StrictMode>
    <AppProvider>
      <HomePage />
    </AppProvider>
  </StrictMode>,
);
