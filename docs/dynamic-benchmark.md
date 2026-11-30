# 昆杜尔两区域秒级动态基准

独立流程使用 ANDES 2.0.0 的昆杜尔两区域数据和交流 RMS 微分代数模型。工作簿提供同步机、调速器和励磁系统。默认对照在 2 s 开断 `Line_8`，处理组与对照共享该初扰，随后在 3 s 开断 `Line_5`。另运行无扰动工况以及两组的半步长复算。

```powershell
python -m venv .dynamic-venv
& .\.dynamic-venv\Scripts\python.exe -m pip install -r python/requirements-dynamic.txt
& .\.dynamic-venv\Scripts\python.exe python/dynamic_benchmark.py --output runs/kundur-seconds
```

输出目录应是新目录。模型方程在单进程中生成，各轨迹顺序计算。改变线路、时刻、截止时间或步长可通过 `--help` 查阅。基准将每条原步长轨迹限制在 20,000 个名义步以内。失稳、数值终止或验收失败会返回错误。

`audit.json` 存储算例和轨迹散列、软件版本、实际开断回调时刻、初始化残差、无扰动漂移、干预前匹配误差与半步长差异。每份 NPZ 含物理秒时间向量、母线电压与相角、同步机转子频率和相角及线路状态。频率是同步机转速换算的电气频率。开断瞬间的样本在开断前求解和储存，第一次严格晚于开断时刻的样本来自开断后的网络。

基准核对保护时序实验所需的时间、动作和数值一致性。算例的后续开断来自预设调度。完整的 IEEE118 秒级保护级联还需要与 IEEE118 工况相配的动态参数、继电保护和独立基准数据。

数据和运行接口见 [ANDES 时域教程](https://docs.andes.app/en/v2.0.0/tutorials/04-time-domain.html)。求解器方法和作者验证见 [Cui、Li 与 Tomsovic](https://arxiv.org/abs/2002.09455)。
