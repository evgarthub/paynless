import { useAuth } from "../contexts/AuthContext";
import { useEffect, useRef } from "react";
import { useNavigate, useSearchParams } from "react-router-dom";

export default function AuthCallback() {
  const { setToken } = useAuth();
  const navigate = useNavigate();
  const [searchParams] = useSearchParams();
  const handled = useRef(false);

  useEffect(() => {
    if (handled.current) return;
    handled.current = true;

    const params = searchParams || new URLSearchParams(window.location.search);
    const token = params.get("token");
    if (token) {
      setToken(token);
      const stored = sessionStorage.getItem("post_login_redirect");
      sessionStorage.removeItem("post_login_redirect");
      const target =
        stored && stored.startsWith("/") && !stored.startsWith("//")
          ? stored
          : "/";
      navigate(target, { replace: true });
    } else {
      navigate("/login", { replace: true });
    }
  }, [setToken, navigate, searchParams]);

  return (
    <div className="min-h-screen flex items-center justify-center">
      <div className="text-gray-400">Signing in...</div>
    </div>
  );
}
